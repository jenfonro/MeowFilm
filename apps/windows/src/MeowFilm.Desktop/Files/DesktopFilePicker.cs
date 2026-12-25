using Microsoft.UI.Xaml;
using Microsoft.Windows.Storage.Pickers;
namespace MeowFilm.Desktop;
public static class DesktopFilePicker
{
 public static async Task<string?> OpenAsync(FrameworkElement owner,string action,params string[] extensions){var p=new FileOpenPicker((DesktopWindow.GetWindow(owner)??throw new InvalidOperationException("FILE_PICKER_OWNER_NOT_ATTACHED")).AppWindow.Id){CommitButtonText=action};foreach(var e in extensions)p.FileTypeFilter.Add(e);return(await p.PickSingleFileAsync())?.Path;}
 public static async Task<string[]?> OpenMultipleAsync(FrameworkElement owner,string action,params string[] extensions){var p=new FileOpenPicker((DesktopWindow.GetWindow(owner)??throw new InvalidOperationException("FILE_PICKER_OWNER_NOT_ATTACHED")).AppWindow.Id){CommitButtonText=action};foreach(var e in extensions)p.FileTypeFilter.Add(e);var f=await p.PickMultipleFilesAsync();return f.Count==0?null:f.Select(x=>x.Path).ToArray();}
 public static async Task<string?> SaveAsync(FrameworkElement owner,string action,string name,string extension){var p=new FileSavePicker((DesktopWindow.GetWindow(owner)??throw new InvalidOperationException("FILE_PICKER_OWNER_NOT_ATTACHED")).AppWindow.Id){CommitButtonText=action,SuggestedFileName=name,DefaultFileExtension=extension};p.FileTypeChoices.Add(extension,new List<string>{extension});return(await p.PickSaveFileAsync())?.Path;}
 public static Task WriteAllBytesAtomicAsync(string path,byte[] bytes,CancellationToken token=default)=>AtomicAsync(path,async s=>await s.WriteAsync(bytes,token),token);
 public static Task WriteAllTextAtomicAsync(string path,string text,CancellationToken token=default)=>AtomicAsync(path,async s=>{using var w=new StreamWriter(s,leaveOpen:true);await w.WriteAsync(text);await w.FlushAsync(token);},token);
 private static async Task AtomicAsync(string path,Func<FileStream,Task> write,CancellationToken token){var tmp=path+".tmp";try{await using(var s=new FileStream(tmp,FileMode.Create,FileAccess.Write,FileShare.None,65536,true))await write(s);token.ThrowIfCancellationRequested();File.Move(tmp,path,true);}catch{if(File.Exists(tmp))File.Delete(tmp);throw;}}
}
