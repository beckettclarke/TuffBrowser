using Tuff.Model;
using Windows.Security.Credentials.UI;

namespace Tuff;

/// <summary>Asks for Windows Hello (a face, a finger or the PIN) before a saved secret shows. On a PC without it, being signed in
/// to Windows is all there is to go by, as in other browsers.</summary>
public static class OwnerCheck
{
    private static readonly TimeSpan s_lasts = TimeSpan.FromMinutes(1);
    private static DateTime s_passed;

    /// <param name="always">Even if it was just answered: a card's number, say.</param>
    public static async Task<bool> Pass(nint window, string why, bool always = false)
    {
        if (!always && DateTime.UtcNow - s_passed < s_lasts) return true;
        try
        {
            if (await UserConsentVerifier.CheckAvailabilityAsync() != UserConsentVerifierAvailability.Available) return true;
            var result = await UserConsentVerifierInterop.RequestVerificationForWindowAsync(window, why);
            if (result != UserConsentVerificationResult.Verified) return false;
            s_passed = DateTime.UtcNow;
            return true;
        }
        catch (Exception e) { Log.Write($"Windows Hello: {e.Message}"); return false; }
    }
}
