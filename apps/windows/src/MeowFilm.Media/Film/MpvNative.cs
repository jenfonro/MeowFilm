using System.Runtime.InteropServices;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;
using MeowFilm.Core.Media;

namespace MeowFilm.Media;

internal static class MpvNative
{
    internal const string Library = "libmpv-2.dll";
    private static readonly Lazy<nint> library = new(LoadLibrary);

    static MpvNative() => NativeLibrary.SetDllImportResolver(typeof(MpvNative).Assembly, ResolveLibrary);

    private static nint ResolveLibrary(string name, Assembly assembly, DllImportSearchPath? searchPath) =>
        name == Library ? library.Value : 0;

    private static nint LoadLibrary()
    {
        string directory = Path.Combine(AppContext.BaseDirectory, "mpv-kernel");
        string binary = Path.Combine(directory, Library);
        using var receipt = JsonDocument.Parse(File.ReadAllText(Path.Combine(directory, "build-receipt.json")));
        var root = receipt.RootElement;
        if (root.GetProperty("schema").GetInt32() != 1 ||
            root.GetProperty("identity").GetString() != MpvKernelBuild.Identity)
            throw new PlaybackException(PlaybackError.NativeUnavailable);
        using var stream = File.OpenRead(binary);
        string checksum = Convert.ToHexString(SHA256.HashData(stream)).ToLowerInvariant();
        if (!string.Equals(checksum, root.GetProperty("dllSha256").GetString(), StringComparison.Ordinal))
            throw new PlaybackException(PlaybackError.NativeUnavailable);
        return NativeLibrary.Load(binary);
    }
    internal const int FormatFlag = 3;
    internal const int FormatString = 1;
    internal const int FormatOsdString = 2;
    internal const int FormatFlagValue = 3;
    internal const int FormatInt64 = 4;
    internal const int FormatDouble = 5;
    internal const int FormatNode = 6;
    internal const int FormatNodeArray = 7;
    internal const int FormatNodeMap = 8;
    internal const int FormatByteArray = 9;
    internal const int FormatNone = 0;
    internal const int ErrorPropertyNotFound = -8;
    internal const int ErrorPropertyFormat = -9;
    internal const int ErrorPropertyUnavailable = -10;
    internal const int EventNone = 0;
    internal const int EventShutdown = 1;
    internal const int EventLogMessage = 2;
    internal const int EventStartFile = 6;
    internal const int EventEndFile = 7;
    internal const int EventFileLoaded = 8;
    internal const int EventVideoReconfig = 17;
    internal const int EventSeek = 20;
    internal const int EventPlaybackRestart = 21;
    internal const int EventPropertyChange = 22;
    internal const int EndReasonRedirect = 5;
    internal const int EndReasonEof = 0;
    internal const int EndReasonError = 4;
    internal const int ErrorSuccess = 0;
    internal const int ErrorEventQueueFull = -1;
    internal const int RenderApiD3D11 = 3;
    internal const int RenderParamInvalid = 0;
    internal const int RenderParamApiType = 1;
    internal const int RenderParamD3D11Init = 21;
    internal const int RenderParamD3D11Fbo = 22;
    internal const int RenderParamBlockForTargetTime = 12;
    internal const int RenderParamNextFrameInfo = 11;
    internal const int RenderFrameInfoPresent = 1;
    internal const int RenderFrameInfoRedraw = 2;
    internal const int RenderFrameInfoRepeat = 4;
    internal const int RenderFrameInfoBlockVsync = 8;
    internal static readonly Guid MultithreadIid = new("9b7e4e00-342c-4106-a19f-4f2704f689f0");

    [StructLayout(LayoutKind.Sequential)]
    internal struct RenderParam
    {
        internal int Type;
        internal nint Data;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct D3D11InitParams
    {
        internal nint Device;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct D3D11Fbo
    {
        internal nint Texture;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RenderFrameInfo
    {
        internal ulong Flags;
        internal long TargetTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Node
    {
        internal NodeUnion Value;
        internal int Format;
    }

    [StructLayout(LayoutKind.Explicit)]
    internal struct NodeUnion
    {
        [FieldOffset(0)] internal nint String;
        [FieldOffset(0)] internal int Flag;
        [FieldOffset(0)] internal long Int64;
        [FieldOffset(0)] internal double Double;
        [FieldOffset(0)] internal nint List;
        [FieldOffset(0)] internal nint Bytes;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct NodeList
    {
        internal int Count;
        internal nint Values;
        internal nint Keys;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct Event
    {
        internal int EventId;
        internal int Error;
        internal ulong ReplyUserdata;
        internal nint Data;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct EventProperty
    {
        internal nint Name;
        internal int Format;
        internal nint Data;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct EventLogMessageData
    {
        internal nint Prefix;
        internal nint Level;
        internal nint Text;
        internal int LogLevel;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct EndFileEvent
    {
        internal int Reason;
        internal int Error;
        internal long PlaylistEntryId;
        internal long PlaylistInsertId;
        internal int PlaylistInsertNumEntries;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RenderStats
    {
        internal ulong Frame;
        internal ulong FrameCount;
        internal ulong Dropped;
        internal ulong Mistimed;
    }

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void RenderUpdateCallback(nint context);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    internal delegate void WakeupCallback(nint context);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern nint mpv_create();

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_initialize(nint handle);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_terminate_destroy(nint handle);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_set_option_string(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_set_property_string(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string value);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_set_property(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        int format, nint data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_get_property(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        int format, nint data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_set_property_async(nint handle, ulong userdata,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, int format, nint data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_get_property_async(nint handle, ulong userdata,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string name, int format);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern nint mpv_get_property_string(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string name);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_free(nint data);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_free_node_contents(ref Node node);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_command(nint handle, [In] nint[] args);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_observe_property(nint handle, ulong userdata, [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
        int format);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern ulong mpv_render_context_update(nint context);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_request_event(nint handle, int eventId, int enable);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern nint mpv_wait_event(nint handle, double timeoutSeconds);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_wakeup(nint handle);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_set_wakeup_callback(nint handle, WakeupCallback? callback, nint context);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_render_context_create(out nint context, nint handle, [In] RenderParam[] parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_render_context_set_update_callback(nint context,
        RenderUpdateCallback? callback, nint callbackContext);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_render_context_render(nint context, [In] RenderParam[] parameters);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_request_log_messages(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string level);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_render_context_report_swap(nint context);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern int mpv_render_context_get_info(nint context, [In, Out] RenderParam parameter);

    [DllImport(Library, CallingConvention = CallingConvention.Cdecl)]
    internal static extern void mpv_render_context_free(nint context);

    internal static string TakeString(nint value)
    {
        if (value == 0) return "";
        try { return Marshal.PtrToStringUTF8(value) ?? ""; }
        finally { mpv_free(value); }
    }

    internal static int Check(int result)
    {
        if (result < 0) throw new PlaybackException(MapError(result));
        return result;
    }

    internal static string MapError(int result) => result switch
    {
        -1 => PlaybackError.InvalidRequest,
        -2 => PlaybackError.NativeUnavailable,
        -3 => PlaybackError.InvalidRequest,
        -4 => PlaybackError.UnsupportedUri,
        -6 => PlaybackError.CommandFailed,
        _ => PlaybackError.PlaybackFailed
    };
}
