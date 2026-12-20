import Foundation

// The Discord login's navigation and capture rules, asked directly.
//
// A bug in a navigation delegate is invisible until somebody tries to sign in,
// and by then it looks like a broken account rather than a broken rule — so
// the rules are compiled from the app's own source (DiscordLoginView.swift)
// and asked here, the same way scripts/check-signin.sh asks SignInNavigation.
//
// The cases are the ones a real Discord login actually contains: the login
// form, the app routes a completed sign-in lands on, the regional and
// canary hosts, and the lookalike hosts a looser check would accept.

var failures = 0
var checks = 0

func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    checks += 1
    if ok {
        print("  ok   \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        failures += 1
        print("  FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func expectAllowed(_ label: String, _ url: String?, _ want: Bool) {
    let got = DiscordLoginRules.isAllowedWebURL(url.flatMap(URL.init(string:)))
    check("\(label) → \(want ? "allow" : "cancel")", got == want, got == want ? "" : "got \(got)")
}

func expectShape(_ label: String, _ token: String, _ want: Bool) {
    let got = DiscordLoginRules.isTokenShape(token)
    check("\(label) → \(want ? "accept" : "reject")", got == want, got == want ? "" : "got \(got)")
}

print("discord login: where the web view may navigate")

// ---- Discord's own hosts ----------------------------------------------------

expectAllowed("the login page", "https://discord.com/login", true)
expectAllowed("the app route", "https://discord.com/app", true)
expectAllowed("the channels route", "https://discord.com/channels/@me", true)
expectAllowed("a canary host", "https://canary.discord.com/app", true)
expectAllowed("a ptb host", "https://ptb.discord.com/app", true)
expectAllowed("the legacy host", "https://discordapp.com/login", true)
expectAllowed("a legacy subdomain", "https://ptb.discordapp.com/app", true)
expectAllowed("plain http on the right host", "http://discord.com/login", true)
expectAllowed("the default https port", "https://discord.com:443/app", true)

// ---- lookalikes and everything else ------------------------------------------

// A suffix match without the dot accepts discord.com.evil.test; the dot is the
// entire difference between that and canary.discord.com.
expectAllowed("a lookalike suffix host", "https://discord.com.evil.test/login", false)
expectAllowed("a lookalike prefix host", "https://notdiscord.com/login", false)
expectAllowed("an unrelated site", "https://example.com/", false)
expectAllowed("a google host", "https://accounts.google.com/ServiceLogin", false)
expectAllowed("no host at all", "https:///login", false)
expectAllowed("no URL", nil, false)

// ---- schemes that are not web pages ------------------------------------------

// A main-frame URL that is not http(s) would be handed to another app, taking
// the sign-in with it — the same failure class the Google sign-in rules exist
// to prevent. Upstream's check reads only the host because Android's WebView
// cannot load these schemes anyway; WebKit hands them to the system, so the
// scheme is part of the decision here.
expectAllowed("the discord app link", "discord://-/channels/@me", false)
expectAllowed("an itms-apps link", "itms-apps://apps.apple.com/app/id123", false)
expectAllowed("ftp on the right host", "ftp://discord.com/login", false)
expectAllowed("a file URL", "file:///etc/passwd", false)

print("discord login: what may be captured as a token")

// Three dot-separated segments, at least fifty characters, no whitespace.
// Shape only — validation against Discord happens after capture.
let realistic = [24, 6, 32].map { String(repeating: "x", count: $0) }.joined(separator: ".")
expectShape("a realistic token", realistic, true)
expectShape("a short token", "abc.def.ghi", false)
expectShape("one segment too few", "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmn", false)
expectShape("one segment too many", "aaa.bbb.ccc.ddd.eee.fee.ggg.hhh.iii.jjj.kkk.lll.mmm", false)
expectShape("whitespace inside", "MTIzNDU2Nzg5MDEyMzQ1Njc4OTA.GhIjKl.MnOpQrStUv WxYz0123456789abcdefghij", false)
expectShape("arbitrary page text", "Sign in to Discord. BitChord reads the token Discord stores locally.", false)
expectShape("an empty alert", "", false)
expectShape("the string null", "null", false)

print("")
if failures > 0 {
    print("\(failures) of \(checks) checks FAILED")
    exit(1)
}
print("all \(checks) checks passed")
