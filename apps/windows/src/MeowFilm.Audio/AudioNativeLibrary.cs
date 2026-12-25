using System.IO;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using FFmpeg.AutoGen;
using MeowFilm.Core.Debug;
using MeowFilm.Core.Media;

namespace MeowFilm.Audio;

/// <summary>Process-lifetime audio FFmpeg &amp; native WASAPI mappings, independent of the video plugin.</summary>
internal static unsafe class AudioNativeLibrary
{
    private static readonly object Gate = new();
    private static readonly av_log_set_callback_callback DiscardNativeLog = (_, _, _, _) => { };
    private static readonly av_log_set_callback_callback DebugNativeLog = HandleNativeLog;
    private static Dictionary<string, IntPtr>? _libraries;
    private static IntPtr _wasapiHandle;

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate uint VersionFunction();

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate IntPtr IdentityFunction();

    [DllImport("ucrtbase", CallingConvention = CallingConvention.Cdecl)]
    private static extern int vsnprintf(byte* buffer, nuint size, byte* format, byte* args);

    static AudioNativeLibrary()
    {
        NativeLibrary.SetDllImportResolver(typeof(AudioNativeLibrary).Assembly, (name, _, _) =>
        {
            if (string.Equals(name, "meowfilm_audio_wasapi", StringComparison.OrdinalIgnoreCase))
            {
                EnsureLoaded();
                return _wasapiHandle;
            }
            return IntPtr.Zero;
        });
    }

    internal static void EnsureLoaded()
    {
        lock (Gate)
        {
            if (_libraries is not null && _wasapiHandle != IntPtr.Zero) return;
            if (!OperatingSystem.IsWindows() || RuntimeInformation.ProcessArchitecture != Architecture.X64)
                throw new PlaybackException(PlaybackError.NativeUnavailable);

            var libraries = new Dictionary<string, IntPtr>(StringComparer.Ordinal);
            IntPtr wasapiHandle = IntPtr.Zero;
            try
            {
                string root = Path.Combine(AppContext.BaseDirectory, "audio-kernel", "win-x64");
                foreach (var library in AudioKernelBuild.Libraries)
                {
                    var handle = NativeLibrary.Load(Path.Combine(root, library.File), typeof(AudioNativeLibrary).Assembly,
                        DllImportSearchPath.UseDllDirectoryForDependencies | DllImportSearchPath.System32);
                    libraries.Add(library.Name, handle);
                    uint version = Marshal.GetDelegateForFunctionPointer<VersionFunction>(
                        NativeLibrary.GetExport(handle, library.Name + "_version"))();
                    if (!ffmpeg.LibraryVersionMap.TryGetValue(library.Name, out int major) ||
                        major != (int)(version >> 16))
                        throw new PlaybackException(PlaybackError.NativeUnavailable);
                }

                wasapiHandle = NativeLibrary.Load(Path.Combine(root, AudioKernelBuild.WasapiFile),
                    typeof(AudioNativeLibrary).Assembly,
                    DllImportSearchPath.UseDllDirectoryForDependencies | DllImportSearchPath.System32);
                uint wasapiAbi = Marshal.GetDelegateForFunctionPointer<VersionFunction>(
                    NativeLibrary.GetExport(wasapiHandle, "meow_audio_wasapi_abi_version"))();
                string? wasapiIdentity = Marshal.PtrToStringAnsi(Marshal.GetDelegateForFunctionPointer<IdentityFunction>(
                    NativeLibrary.GetExport(wasapiHandle, "meow_audio_wasapi_build_identity"))());
                if (wasapiAbi != AudioKernelBuild.WasapiAbiVersion ||
                    !string.Equals(wasapiIdentity, AudioKernelBuild.WasapiIdentity, StringComparison.Ordinal))
                    throw new PlaybackException(PlaybackError.NativeUnavailable);

                ffmpeg.RootPath = root;
                DynamicallyLoadedBindings.FunctionResolver = new VerifiedResolver(libraries);
                DynamicallyLoadedBindings.ThrowErrorIfFunctionNotFound = true;
                DynamicallyLoadedBindings.Initialize();
                if (DebugLog.IsEnabled)
                {
                    ffmpeg.av_log_set_level(ffmpeg.AV_LOG_WARNING);
                    ffmpeg.av_log_set_callback(DebugNativeLog);
                }
                else
                {
                    ffmpeg.av_log_set_callback(DiscardNativeLog);
                    ffmpeg.av_log_set_level(ffmpeg.AV_LOG_QUIET);
                }
                _libraries = libraries;
                _wasapiHandle = wasapiHandle;
            }
            catch
            {
                if (wasapiHandle != IntPtr.Zero) NativeLibrary.Free(wasapiHandle);
                foreach (var handle in libraries.Values.Reverse()) NativeLibrary.Free(handle);
                throw new PlaybackException(PlaybackError.NativeUnavailable);
            }
        }
    }

    private static void HandleNativeLog(void* avcl, int level, string fmt, byte* vl)
    {
        if (!DebugLog.IsEnabled || level > ffmpeg.AV_LOG_WARNING || string.IsNullOrEmpty(fmt)) return;
        byte* buf = stackalloc byte[512];
        byte[] fmtBytes = System.Text.Encoding.UTF8.GetBytes(fmt + "\0");
        fixed (byte* pFmt = fmtBytes)
        {
            int len = vsnprintf(buf, 512, pFmt, vl);
            buf[511] = 0;
            if (len <= 0) return;
            string raw = Marshal.PtrToStringUTF8((IntPtr)buf, Math.Min(len, 511))?.Trim() ?? "";
            if (raw.Length == 0) return;
            string sanitized = Regex.Replace(raw, @"https?://\S+", "[url]");
            if (level <= ffmpeg.AV_LOG_ERROR)
                DebugLog.Error(DebugCategories.MusicPlayback, "ffmpeg-audio", "native.log", new { level, message = sanitized });
            else
                DebugLog.Warn(DebugCategories.MusicPlayback, "ffmpeg-audio", "native.log", new { level, message = sanitized });
        }
    }

    private sealed class VerifiedResolver(IReadOnlyDictionary<string, IntPtr> libraries) : IFunctionResolver
    {
        public T GetFunctionDelegate<T>(string libraryName, string functionName, bool throwOnError = true)
        {
            if (libraries.TryGetValue(libraryName, out var library) &&
                NativeLibrary.TryGetExport(library, functionName, out var address))
                return (T)(object)Marshal.GetDelegateForFunctionPointer(address, typeof(T));
            if (throwOnError) throw new EntryPointNotFoundException(functionName);
            return default!;
        }
    }
}
