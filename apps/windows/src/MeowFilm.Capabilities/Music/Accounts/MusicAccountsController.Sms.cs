using Microsoft.UI.Dispatching;

namespace MeowFilm.Capabilities;

public sealed partial class MusicAccountsController
{
    private long smsRetryUntil;
    private DispatcherQueueTimer? smsTimer;
    private int SmsRetrySeconds => (int)Math.Max(0, Math.Ceiling((smsRetryUntil - Environment.TickCount64) / 1000d));
    public bool HasAccountSms { get; private set; }
    public bool ShowAccountSms => SelectedAccount?.Platform == "wy";
    public bool CanSendAccountSms => CanLoginAccountSms && SmsRetrySeconds == 0;
    public bool CanLoginAccountSms => HasAccountSms && ShowAccountSms && CanManageAccount;
    public string AccountSmsSendText => SmsRetrySeconds switch { 0 => "发送验证码", var seconds => $"{seconds}秒后重发" };

    internal async Task BeginAccountSmsAsync()
    {
        qrCancellation?.Cancel();
        await qrTransitions.WaitAsync();
        try
        {
            await CancelQrCoreAsync();
            accountStatus = "";
            HasAccountSms = true;
            StartSmsTimer();
            AccountBindings();
        }
        finally { qrTransitions.Release(); }
    }

    private void StartSmsTimer()
    {
        StopSmsTimer();
        if (SmsRetrySeconds == 0) return;
        smsTimer = dispatcher.CreateTimer();
        smsTimer.Interval = TimeSpan.FromSeconds(1);
        smsTimer.IsRepeating = true;
        smsTimer.Tick += SmsTick;
        smsTimer.Start();
    }

    private void SmsTick(DispatcherQueueTimer sender, object args)
    {
        if (SmsRetrySeconds == 0) StopSmsTimer();
        Changed(nameof(AccountSmsSendText));
        Changed(nameof(CanSendAccountSms));
    }

    private void StopSmsTimer()
    {
        if (smsTimer is null) return;
        smsTimer.Stop();
        smsTimer.Tick -= SmsTick;
        smsTimer = null;
    }

    private void LeaveAccountSms()
    {
        HasAccountSms = false;
        StopSmsTimer();
    }

    public async Task SendAccountSmsAsync(string phone, string countryCode = "86")
    {
        if (!CanSendAccountSms) return;
        accountMutationBusy = true; AccountBindings();
        try
        {
            var reply = await accounts.SendSmsAsync("wy", phone, countryCode);
            smsRetryUntil = Environment.TickCount64 + reply.RetryAfterSeconds * 1000L;
            if (!HasAccountSms) return;
            StartSmsTimer();
            accountStatus = "验证码已发送";
        }
        finally { accountMutationBusy = false; AccountBindings(); }
    }

    public async Task LoginAccountSmsAsync(string phone, string countryCode, string captcha)
    {
        if (!CanLoginAccountSms) return;
        accountMutationBusy = true; AccountBindings();
        try
        {
            await accounts.LoginSmsAsync("wy", phone, countryCode, captcha);
            LeaveAccountSms();
            await ReadAccountsAsync();
            accountStatus = "登录成功";
            LoginSucceeded?.Invoke("wy");
        }
        finally { accountMutationBusy = false; AccountBindings(); }
    }
}
