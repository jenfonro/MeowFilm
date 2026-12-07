namespace MeowFilm.Capabilities;

public sealed partial class MusicAccountsController
{
    private long smsRetryUntil;
    public bool HasAccountSms { get; private set; }
    public bool ShowAccountSms => SelectedAccount?.Platform == "wy";
    public bool CanSendAccountSms => ShowAccountSms && DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() >= smsRetryUntil;
    public bool CanLoginAccountSms => ShowAccountSms;
    public string AccountSmsSendText => CanSendAccountSms ? "发送验证码" : "稍后重发";
    public async Task SendAccountSmsAsync(string phone, string countryCode = "86")
    {
        await CancelAccountAsync();
        if (!CanSendAccountSms) return;
        var reply = await accounts.SendSmsAsync("wy", phone, countryCode);
        smsRetryUntil = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() + reply.RetryAfterSeconds * 1000L;
        HasAccountSms = true;
        accountStatus = "验证码已发送"; AccountBindings();
    }
    public async Task LoginAccountSmsAsync(string phone, string countryCode, string captcha)
    {
        await CancelAccountAsync();
        accountMutationBusy = true; AccountBindings();
        try
        {
            await accounts.LoginSmsAsync("wy", phone, countryCode, captcha);
            HasAccountSms = false;
            await ReadAccountsAsync();
            accountStatus = "登录成功";
        }
        finally { accountMutationBusy = false; AccountBindings(); }
    }
    public Task LeaveAccountSmsAsync() => CancelAccountAsync();
}
