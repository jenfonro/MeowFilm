using System.Collections.Specialized;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation.Collections;

namespace MeowFilm.Desktop.Artwork;

public sealed record ArtworkItemResource(string Slot, string Address, string DisplayIdentity = "")
{
    public static IEnumerable<ArtworkItemResource> Cover(string? address, string displayIdentity = "") =>
        string.IsNullOrEmpty(address) ? [] : [new("cover", address, displayIdentity ?? "")];

    public static IEnumerable<ArtworkItemResource> Cover(IEnumerable<string> addresses, string displayIdentity = "") =>
        addresses.Where(address => !string.IsNullOrEmpty(address)).Distinct(StringComparer.Ordinal)
            .Select(address => new ArtworkItemResource("cover", address, displayIdentity ?? ""));
}

/// <summary>Lightweight container-item lifecycle helper for virtualized ListViewBase artwork slots.</summary>
public sealed class ArtworkItemsScope
{
    private static readonly DependencyProperty ScopeProperty = DependencyProperty.RegisterAttached(
        "Scope", typeof(ArtworkItemsScope), typeof(ArtworkItemsScope), new PropertyMetadata(null));

    public static readonly DependencyProperty ItemKeySelectorProperty = DependencyProperty.RegisterAttached(
        "ItemKeySelector", typeof(Func<object, object>), typeof(ArtworkItemsScope), new PropertyMetadata(null,
            (view, _) => { if (view.GetValue(ScopeProperty) is ArtworkItemsScope scope) scope.ClearObserved(); }));

    public static void SetItemKeySelector(DependencyObject view, Func<object, object>? value) => view.SetValue(ItemKeySelectorProperty, value);
    public static Func<object, object>? GetItemKeySelector(DependencyObject view) => view.GetValue(ItemKeySelectorProperty) as Func<object, object>;

    public static readonly DependencyProperty ItemResourcesSelectorProperty = DependencyProperty.RegisterAttached(
        "ItemResourcesSelector", typeof(Func<object, IEnumerable<ArtworkItemResource>>), typeof(ArtworkItemsScope), new PropertyMetadata(null,
            (view, _) => { if (view.GetValue(ScopeProperty) is ArtworkItemsScope scope) scope.ReconcileItems(); }));

    public static void SetItemResourcesSelector(DependencyObject view, Func<object, IEnumerable<ArtworkItemResource>>? value) =>
        view.SetValue(ItemResourcesSelectorProperty, value);
    public static Func<object, IEnumerable<ArtworkItemResource>>? GetItemResourcesSelector(DependencyObject view) =>
        view.GetValue(ItemResourcesSelectorProperty) as Func<object, IEnumerable<ArtworkItemResource>>;

    private readonly ListViewBase list;
    private readonly Dictionary<ItemIdentity, Observation> observed = [];
    private readonly Dictionary<ItemIdentity, Dictionary<string, RetainedSlot>> retained = [];
    private readonly Dictionary<DependencyObject, Dictionary<ArtworkImage, Binding>> bindings = [];
    private INotifyCollectionChanged? sourceNotifications;
    private readonly long sourceCallback;
    private bool retired;

    private sealed record RetainedSlot(string Address, string[] PrecedingCandidates, string DisplayIdentity, ArtworkPixelTier Tier, IArtworkLease Lease);

    private sealed class Observation(INotifyPropertyChanged item, ArtworkItemResource[] resources)
    {
        public INotifyPropertyChanged Item { get; } = item;
        public ArtworkItemResource[] Resources { get; set; } = resources;
        public PropertyChangedEventHandler Handler { get; set; } = null!;
    }

    internal readonly struct ItemIdentity(object value, bool stable) : IEquatable<ItemIdentity>
    {
        private readonly object value = value;
        private readonly bool stable = stable;
        public bool Equals(ItemIdentity other) => stable == other.stable && (stable ? Equals(value, other.value) : ReferenceEquals(value, other.value));
        public override bool Equals(object? other) => other is ItemIdentity key && Equals(key);
        public override int GetHashCode() => stable ? value.GetHashCode() : System.Runtime.CompilerServices.RuntimeHelpers.GetHashCode(value);
    }

    private ItemIdentity Key(object item) => GetItemKeySelector(list) is { } selector ? new(selector(item), true) : new(item, false);

    private ArtworkItemsScope(ListViewBase list)
    {
        this.list = list;
        list.Items.VectorChanged += ItemsChanged;
        sourceCallback = list.RegisterPropertyChangedCallback(ItemsControl.ItemsSourceProperty, (_, _) => ObserveSource());
        ObserveSource();
        list.ContainerContentChanging += ContainerChanged;
        list.Unloaded += Unloaded;
    }

    internal static Binding? Find(ArtworkImage image)
    {
        DependencyObject? container = null;
        for (DependencyObject? node = image; node is not null; node = VisualTreeHelper.GetParent(node))
        {
            if (node is ListViewItem or GridViewItem) container = node;
            if (node is not ListViewBase list) continue;
            if (container is null) return null;
            var scope = list.GetValue(ScopeProperty) as ArtworkItemsScope;
            if (scope is null || scope.retired) { scope = new(list); list.SetValue(ScopeProperty, scope); }
            if (scope.bindings.TryGetValue(container, out var priorImages) && priorImages.TryGetValue(image, out var prior)) prior.Detach();
            if (!scope.bindings.TryGetValue(container, out var images)) scope.bindings.Add(container, images = []);
            var binding = new Binding(scope, container, list.ItemFromContainer(container), image);
            images[image] = binding;
            return binding;
        }
        return null;
    }

    private void ContainerChanged(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (!bindings.TryGetValue(args.ItemContainer, out var images)) return;
        if (!args.InRecycleQueue && args.Item is { } item)
            ObserveItem(item);
        foreach (var image in images.Keys.ToArray())
            image.NativeItemChanged(args.InRecycleQueue);
    }

    private void ObserveSource()
    {
        if (sourceNotifications is not null) sourceNotifications.CollectionChanged -= SourceChanged;
        sourceNotifications = list.ItemsSource as INotifyCollectionChanged;
        if (sourceNotifications is not null) sourceNotifications.CollectionChanged += SourceChanged;
        ReconcileItems();
    }

    private void ItemsChanged(IObservableVector<object> sender, IVectorChangedEventArgs args)
    {
        if (sourceNotifications is null) ReconcileItems();
    }

    private void SourceChanged(object? sender, NotifyCollectionChangedEventArgs args)
    {
        if (args.Action == NotifyCollectionChangedAction.Reset) { ReconcileItems(); return; }
        if (args.Action == NotifyCollectionChangedAction.Move) return;
        object[] incoming = args.NewItems?.Cast<object>().ToArray() ?? [];
        var incomingKeys = incoming.Select(Key).ToHashSet();
        foreach (var item in args.OldItems?.Cast<object>() ?? [])
        {
            var key = Key(item);
            if (!incomingKeys.Contains(key)) StopObserving(key);
        }
        foreach (var item in incoming)
            ObserveItem(item);
    }

    private void ReconcileItems()
    {
        var currentItems = list.ItemsSource is System.Collections.IEnumerable source ? source.Cast<object>().ToArray() : list.Items.ToArray();
        var members = currentItems.Select(Key).ToHashSet();
        foreach (var key in observed.Keys.Where(k => !members.Contains(k)).ToArray())
            StopObserving(key);
    }

    private void ObserveItem(object item)
    {
        var key = Key(item);
        var resources = ResolveResources(item);
        if (retained.TryGetValue(key, out var slots))
        {
            foreach (var slot in slots.Keys.ToArray())
                if (!resources.Any(resource => resource.Slot == slot && resource.Address == slots[slot].Address && resource.DisplayIdentity == slots[slot].DisplayIdentity))
                {
                    slots[slot].Lease.Dispose();
                    slots.Remove(slot);
                }
            if (slots.Count == 0) retained.Remove(key);
        }
        if (observed.TryGetValue(key, out var prior) && ReferenceEquals(prior.Item, item)) return;
        StopObserving(key);
        if (item is not INotifyPropertyChanged notification) return;
        var observation = new Observation(notification, ResolveResources(item));
        observation.Handler = (sender, _) =>
        {
            if (!observed.TryGetValue(key, out var current) || !ReferenceEquals(current.Item, sender)) return;
            var changedResources = ResolveResources(item);
            if (current.Resources.SequenceEqual(changedResources)) return;
            current.Resources = changedResources;
            if (retained.TryGetValue(key, out var currentSlots))
            {
                foreach (var slot in currentSlots.Keys.ToArray())
                    if (!changedResources.Any(resource => resource.Slot == slot && resource.Address == currentSlots[slot].Address && resource.DisplayIdentity == currentSlots[slot].DisplayIdentity))
                    { currentSlots[slot].Lease.Dispose(); currentSlots.Remove(slot); }
                if (currentSlots.Count == 0) retained.Remove(key);
            }
            foreach (var images in bindings.Values)
            {
                foreach (var (image, binding) in images)
                {
                    if (binding.Current && binding.SameItemKey(key))
                        image.Restart();
                }
            }
        };
        notification.PropertyChanged += observation.Handler;
        observed.Add(key, observation);
    }

    private ArtworkItemResource[] ResolveResources(object item) =>
        GetItemResourcesSelector(list) is { } selector ? selector(item).ToArray() : [];

    private void StopObserving(ItemIdentity key)
    {
        if (observed.Remove(key, out var prior))
            prior.Item.PropertyChanged -= prior.Handler;
        if (retained.Remove(key, out var slots))
            foreach (var retainedSlot in slots.Values) retainedSlot.Lease.Dispose();
    }

    private void ClearObserved()
    {
        foreach (var key in observed.Keys.ToArray())
            StopObserving(key);
        foreach (var key in retained.Keys.ToArray()) StopObserving(key);
    }

    private void Unloaded(object sender, RoutedEventArgs args)
    {
        if (list.IsLoaded) return;
        retired = true;
        list.Items.VectorChanged -= ItemsChanged;
        list.ContainerContentChanging -= ContainerChanged;
        list.Unloaded -= Unloaded;
        list.UnregisterPropertyChangedCallback(ItemsControl.ItemsSourceProperty, sourceCallback);
        if (sourceNotifications is not null) sourceNotifications.CollectionChanged -= SourceChanged;
        bindings.Clear();
        ClearObserved();
        list.ClearValue(ScopeProperty);
    }

    internal sealed class Binding(ArtworkItemsScope scope, DependencyObject container, object? item, ArtworkImage image)
    {
        private bool recycled;
        private readonly ArtworkItemsScope owner = scope;
        private readonly ItemIdentity identity = item is null ? default : scope.Key(item);

        internal bool Current => !recycled && !owner.retired && item is not null && ReferenceEquals(owner.list.ItemFromContainer(container), item);
        internal bool SameItem(Binding other) => ReferenceEquals(owner, other.owner) && identity.Equals(other.identity);
        internal bool SameItemKey(ItemIdentity key) => identity.Equals(key);

        internal bool MatchesResource(string address, string displayIdentity, string slot)
        {
            if (!Current) return false;
            return GetItemResourcesSelector(owner.list) is not { } selector || selector(item!).Any(resource =>
                resource.Slot == slot && resource.Address == address && resource.DisplayIdentity == displayIdentity);
        }

        internal bool RetainsIdentity(string displayIdentity, string slot)
        {
            if (!Current || displayIdentity.Length == 0) return false;
            return GetItemResourcesSelector(owner.list) is { } selector && selector(item!).Any(resource =>
                resource.Slot == slot && resource.Address.Length > 0 && resource.DisplayIdentity == displayIdentity);
        }

        internal void Recycle() => recycled = true;

        internal void Detach()
        {
            if (owner.bindings.TryGetValue(container, out var images) && images.TryGetValue(image, out var current) && ReferenceEquals(current, this))
            {
                images.Remove(image);
                if (images.Count == 0) owner.bindings.Remove(container);
            }
        }

        internal bool MatchesAnyResource(IReadOnlyList<string> addresses, string displayIdentity, string slot) =>
            addresses.Any(address => MatchesResource(address, displayIdentity, slot));

        internal IArtworkLease? TryAcquireRetained(ArtworkService loader, IReadOnlyList<string> candidates,
            string displayIdentity, string slot, ArtworkPixelTier tier, out string? resolvedAddress,
            out string[] precedingCandidates)
        {
            resolvedAddress = null;
            precedingCandidates = [];
            if (!Current || !owner.retained.TryGetValue(identity, out var slots) || !slots.TryGetValue(slot, out var retainedSlot)) return null;
            int index = -1;
            for (int i = 0; i < candidates.Count; i++)
                if (candidates[i] == retainedSlot.Address) { index = i; break; }
            if (index < 0 || retainedSlot.DisplayIdentity != displayIdentity || retainedSlot.Tier < tier ||
                !MatchesResource(retainedSlot.Address, displayIdentity, slot))
            {
                retainedSlot.Lease.Dispose(); slots.Remove(slot); if (slots.Count == 0) owner.retained.Remove(identity);
                return null;
            }
            bool newHigherPriorityCandidate = candidates.Take(index).Any(address => !retainedSlot.PrecedingCandidates.Contains(address, StringComparer.Ordinal));
            if (newHigherPriorityCandidate) return null;
            var clone = loader.TryCloneLease(retainedSlot.Lease);
            if (clone is null)
            {
                retainedSlot.Lease.Dispose(); slots.Remove(slot); if (slots.Count == 0) owner.retained.Remove(identity);
                return null;
            }
            resolvedAddress = retainedSlot.Address;
            precedingCandidates = retainedSlot.PrecedingCandidates;
            return clone;
        }

        internal void Retain(ArtworkService loader, IArtworkLease lease, string address, IReadOnlyList<string> precedingCandidates,
            string displayIdentity, string slot, ArtworkPixelTier tier)
        {
            if (!Current || !MatchesResource(address, displayIdentity, slot)) return;
            var clone = loader.TryCloneLease(lease);
            if (clone is null) return;
            if (!owner.retained.TryGetValue(identity, out var slots)) owner.retained.Add(identity, slots = []);
            if (slots.Remove(slot, out var previous)) previous.Lease.Dispose();
            slots.Add(slot, new(address, precedingCandidates.ToArray(), displayIdentity, tier, clone));
        }

        internal Task<IArtworkLease> AcquireAsync(ArtworkService loader, string address, string displayIdentity, string slot, CancellationToken token, ArtworkPixelTier tier = ArtworkPixelTier.Regular)
        {
            token.ThrowIfCancellationRequested();
            if (!MatchesResource(address, displayIdentity, slot))
                throw new OperationCanceledException(token);
            owner.ObserveItem(item!);
            return loader.AcquireAsync(address, token, tier);
        }
    }
}
