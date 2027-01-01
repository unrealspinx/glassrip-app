import Foundation

var failed = 0
func check(_ passed: Bool, _ name: String) {
    if !passed { failed += 1; print("FAIL: \(name)") }
}

check(!Scrobble.counts(listened: 30, of: 30), "30 seconds or less never count")
check(!Scrobble.counts(listened: 99, of: 200) && Scrobble.counts(listened: 100, of: 200), "half of it")
check(!Scrobble.counts(listened: 239, of: 900) && Scrobble.counts(listened: 240, of: 900), "or four minutes")
check(!Scrobble.counts(listened: 300, of: 0), "not without a length")

// Expected value made with Python's sorted() and hashlib, as open-source clients sign.
let fields = ["method": "track.scrobble", "api_key": "KEY", "sk": "SESSION", "artist[0]": "Café & Co", "track[0]": "Ink",
              "timestamp[0]": "1700000000", "artist[10]": "B", "artist[1]": "A", "format": "json"]
check(LastFMRequest.signature(fields, secret: "SECRET") == "c1f4fae0376411adfd5f961cca471fe5", "signature")
check(String(decoding: LastFMRequest.body(["a[0]": "Café & Co+1"]), as: UTF8.self) == "a%5B0%5D=Caf%C3%A9%20%26%20Co%2B1", "form body")

let songs = (0..<60).map { Scrobble(artist: "Paper Cranes", title: "Ink \($0)", album: $0 == 0 ? "Paper Town" : nil, duration: 200, time: 1_700_000_000 + $0) }
let sent = Scrobble.fields(songs)
check(sent["track[49]"] == "Ink 49" && sent["track[50]"] == nil, "fifty at most")
check(sent["album[0]"] == "Paper Town" && sent["album[1]"] == nil && sent["timestamp[1]"] == "1700000001", "fields")
print(failed == 0 ? "Scrobble checks passed" : "\(failed) scrobble check(s) failed")
exit(failed == 0 ? 0 : 1)
