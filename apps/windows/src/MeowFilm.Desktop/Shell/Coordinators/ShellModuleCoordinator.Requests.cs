namespace MeowFilm.Desktop;

// Serialized request execution and recovery helpers.
internal sealed partial class ShellModuleCoordinator
{
    private Task AwaitSessionLaneAsync(ModuleSession session, Task previous, CancellationToken token) =>
        previous.WaitAsync(OperationTimeout, token);
}
