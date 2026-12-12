import Foundation

// cloudfetch_test.swift — offline harness for tools/cloudfetch.swift.
// Drives the real parsers, the date/size rules, the remotecache.vdf scanner,
// the Keychain session verbs (against a throwaway service via
// NOITAFORGE_CLOUDFETCH_SERVICE, so the owner's stored cookie is never
// touched) and the usage errors, all in-process. No network is used: nothing
// here reaches Steam, and the Keychain service override keeps the test clear
// of the real "noitaforge-cloudfetch" service.
//
// Build (all three files are library files now; the CLI's @main struct is the
// entry point, and -DCLOUDFETCH_TEST switches it to the harness):
//   xcrun swiftc -parse-as-library -DCLOUDFETCH_TEST tools/cloudfetch_core.swift tools/cloudfetch.swift tools/cloudfetch_test.swift -o build/native/cloudfetch_test
// (the -D flag must be glued to the name: "-D CLOUDFETCH_TEST" is not picked up)
// Run:   build/native/cloudfetch_test [<repo-root>]   (from the repo root)
//
// The real fixture pages (tests/html_data from the MIT-licensed
// pyscsd/steamCloudSaveDownloader repo, fetched into build/scratch/fixtures)
// are optional: their checks SKIP gracefully when absent. The synthetic
// samples below are committed and always run.

var passCount = 0
var failCount = 0

func check(_ label: String, _ diffs: [String]) {
    if diffs.isEmpty {
        print("PASS: \(label)")
        passCount += 1
    } else {
        print("FAIL: \(label)")
        for d in diffs { print("  \(d)") }
        failCount += 1
    }
}

func expectRuntimeThrow(_ body: () throws -> Void) -> [String] {
    do {
        _ = try body()
        return ["expected a RuntimeFault, got success"]
    } catch is RuntimeFault {
        return []
    } catch {
        return ["expected a RuntimeFault, got \(error)"]
    }
}

let tfm = FileManager.default

// MARK: - synthetic samples (committed; always run)

let SAMPLE_SINGLE = """
<html><body>
<table class= "accountTable" >
<thead><tr><th> Folder </th><th> File Name </th><th> File Size </th><th> Date Written </th></tr></thead>
<tbody>
<tr><td> WinAppDataLocalLow </td><td> Nolla_Games_Noita/save00/player.xml </td><td> 1.33 KB </td><td> 6 Aug, 2020 @ 11:49pm</td><td> <a href="https://cdn.steamusercontent.com/filedownload/aaa111">Download</a> </td></tr>
<tr><td> WinAppDataLocalLow </td><td> Nolla_Games_Noita/save03/stats &amp; prefs.xml </td><td> 108 B </td><td> 16 Oct @ 1:49pm</td><td> <a href='https://cdn.steamusercontent.com/filedownload/bbb222'>Download</a> </td></tr>
</tbody>
</table>
</body></html>
"""

let SAMPLE_NEXT_HREF = "https://store.steampowered.com/account/remotestorageapp?appid=881100&index=50"

let SAMPLE_PAGE0 = """
<html><body>
<table class= "accountTable" >
<tbody>
<tr><td> WinAppDataLocalLow </td><td> Nolla_Games_Noita/save00/a.xml </td><td> 108 B </td><td> 6 Aug, 2020 @ 11:49pm</td><td> <a href="https://cdn.steamusercontent.com/filedownload/aaa">Download</a> </td></tr>
<tr><td> WinAppDataLocalLow </td><td> Nolla_Games_Noita/save00/b.xml </td><td> 1.33 KB </td><td> 7 Aug, 2020 @ 9:00am</td><td> <a href="https://cdn.steamusercontent.com/filedownload/bbb">Download</a> </td></tr>
</tbody>
</table>
<a href="\(SAMPLE_NEXT_HREF)">next >></a>
</body></html>
"""

let SAMPLE_LAST = """
<html><body>
<table class= "accountTable" >
<tbody>
<tr><td> WinAppDataLocalLow </td><td> Nolla_Games_Noita/save03/c.xml </td><td> 635 B </td><td> 6 Apr @ 2:07pm</td><td> <a href="https://cdn.steamusercontent.com/filedownload/ccc">Download</a> </td></tr>
<tr><td> WinAppDataLocalLow </td><td> Nolla_Games_Noita/save03/d.xml </td><td> 803.87 KB </td><td> 29 Mar @ 1:24am</td><td> <a href="https://cdn.steamusercontent.com/filedownload/ddd">Download</a> </td></tr>
</tbody>
</table>
<a href="https://store.steampowered.com/account/remotestorageapp?appid=881100&index=0"><< previous</a>
</body></html>
"""

let SAMPLE_ENTITY_NEXT = """
<html><body><a href="\(SAMPLE_NEXT_HREF)">next &gt;&gt;</a></body></html>
"""

let SAMPLE_VDF = """
"881100"
{
\t"ChangeNumber"\t\t"185"
\t"OSType"\t\t"-102"
\t"Nolla_Games_Noita/save00/player.xml"
\t{
\t\t"root"\t\t"12"
\t\t"size"\t\t"0"
\t\t"syncstate"\t\t"2"
\t}
\t"Nolla_Games_Noita/save03/binding.xml"
\t{
\t\t"root"\t\t"12"
\t\t"size"\t\t"2048"
\t}
\t"nf-save00%2Fplayer.xml"
\t{
\t\t"root"\t\t"0"
\t\t"size"\t\t"143715"
\t}
\t"nm-files"
\t{
\t\t"root"\t\t"0"
\t\t"size"\t\t"3125"
\t}
}
"""

// MARK: - tests

func testSyntheticSinglePage() {
    let page = parseListingPage(SAMPLE_SINGLE)
    check("synthetic page: the account table is found", page.tableFound ? [] : ["tableFound is false"])
    check("synthetic page: two rows", page.rows.count == 2 ? [] : ["got \(page.rows.count) rows"])
    guard page.rows.count == 2 else { return }
    let r0 = page.rows[0]
    let r1 = page.rows[1]
    check("row 0: the name is the [1] cell verbatim, folder column not part of it",
          r0.name == "Nolla_Games_Noita/save00/player.xml" && !r0.name.contains("WinAppDataLocalLow")
              ? [] : ["got \"\(r0.name)\""])
    check("row 0: the folder column is captured for display",
          r0.folder == "WinAppDataLocalLow" ? [] : ["got \"\(r0.folder)\""])
    check("row 1: entities decode in names (&amp;)",
          r1.name == "Nolla_Games_Noita/save03/stats & prefs.xml" ? [] : ["got \"\(r1.name)\""])
    check("row 0: size 1.33 KB rounds to 1362 bytes with a rounding epsilon",
          parseSize(r0.sizeText)?.bytes == 1362 && (5...6).contains(parseSize(r0.sizeText)?.epsilon ?? -1)
              ? [] : ["got \(parseSize(r0.sizeText).map { "\($0.bytes) eps \($0.epsilon)" } ?? "nil")"])
    check("row 1: byte sizes are exact (108 B, epsilon 0)",
          parseSize(r1.sizeText)?.bytes == 108 && parseSize(r1.sizeText)?.epsilon == 0
              ? [] : ["got \(parseSize(r1.sizeText).map { "\($0.bytes) eps \($0.epsilon)" } ?? "nil")"])
    check("row 0: the download href is extracted",
          r0.downloadURL == "https://cdn.steamusercontent.com/filedownload/aaa111" ? [] : ["got \"\(r0.downloadURL)\""])
    check("row 1: single-quoted hrefs parse",
          r1.downloadURL == "https://cdn.steamusercontent.com/filedownload/bbb222" ? [] : ["got \"\(r1.downloadURL)\""])
    check("dates: the year-given shape normalizes",
          parseDateNorm(r0.dateText) == "2020-08-06 23:49" ? [] : ["got \(parseDateNorm(r0.dateText) ?? "nil")"])
    let thisYear = Calendar.current.component(.year, from: Date())
    check("dates: the year-less shape takes the current year",
          parseDateNorm(r1.dateText) == "\(thisYear)-10-16 13:49" ? [] : ["got \(parseDateNorm(r1.dateText) ?? "nil")"])
    check("a single page carries no next anchor", page.nextHref == nil ? [] : ["got \(page.nextHref ?? "")"])
}

func testMultiPageFollowing() {
    check("next-link: the literal \"next >>\" anchor is found",
          parseNextHref(SAMPLE_PAGE0) == SAMPLE_NEXT_HREF ? [] : ["got \(parseNextHref(SAMPLE_PAGE0) ?? "nil")"])
    check("next-link: the entity-encoded \"next &gt;&gt;\" anchor is found",
          parseNextHref(SAMPLE_ENTITY_NEXT) == SAMPLE_NEXT_HREF ? [] : ["got \(parseNextHref(SAMPLE_ENTITY_NEXT) ?? "nil")"])
    check("next-link: the previous anchor does not match",
          parseNextHref(SAMPLE_LAST) == nil ? [] : ["got \(parseNextHref(SAMPLE_LAST) ?? "nil")"])

    // Drive the following loop offline: the href-to-page map stands in for
    // the crawl's fetches. The loop must collect both pages and stop when
    // the next anchor disappears.
    let pagesByHref = [SAMPLE_NEXT_HREF: SAMPLE_LAST]
    var url = "https://store.steampowered.com/account/remotestorageapp?appid=881100"
    var current = SAMPLE_PAGE0
    var seen = Set<String>()
    var collected: [String] = []
    var hops = 0
    while !seen.contains(url), hops < 10 {
        seen.insert(url)
        let page = parseListingPage(current)
        collected.append(contentsOf: page.rows.map { $0.name })
        guard let next = page.nextHref else { break }
        guard let deeper = pagesByHref[next] else { break }
        url = next
        current = deeper
        hops += 1
    }
    check("following next links collects every page's rows",
          collected.count == 4 && Set(collected).count == 4 ? [] : ["got \(collected)"])
    check("the loop stops on the missing anchor after one hop", hops == 1 ? [] : ["hops = \(hops)"])
}

func testDateRules() {
    check("dates: \"6 Aug, 2020 @ 11:49pm\"",
          parseDateNorm("6 Aug, 2020 @ 11:49pm") == "2020-08-06 23:49" ? [] : ["got \(parseDateNorm("6 Aug, 2020 @ 11:49pm") ?? "nil")"])
    check("dates: month-first order is tolerated",
          parseDateNorm("Aug 6, 2020 @ 9:05am") == "2020-08-06 09:05" ? [] : ["got \(parseDateNorm("Aug 6, 2020 @ 9:05am") ?? "nil")"])
    check("dates: 12am is midnight",
          parseDateNorm("1 Jan, 2020 @ 12:10am") == "2020-01-01 00:10" ? [] : ["got \(parseDateNorm("1 Jan, 2020 @ 12:10am") ?? "nil")"])
    check("dates: 12pm stays noon",
          parseDateNorm("1 Jan, 2020 @ 12:30pm") == "2020-01-01 12:30" ? [] : ["got \(parseDateNorm("1 Jan, 2020 @ 12:30pm") ?? "nil")"])
    var comps = DateComponents()
    comps.year = 2026; comps.month = 1; comps.day = 5; comps.hour = 12
    if let janNow = Calendar.current.date(from: comps) {
        check("dates: a year-less date in the future rolls back one year",
              parseDateNorm("6 Apr @ 1:06pm", now: janNow) == "2025-04-06 13:06" ? [] : ["got \(parseDateNorm("6 Apr @ 1:06pm", now: janNow) ?? "nil")"])
        check("dates: a year-less date already past keeps this year",
              parseDateNorm("1 Jan @ 1:06pm", now: janNow) == "2026-01-01 13:06" ? [] : ["got \(parseDateNorm("1 Jan @ 1:06pm", now: janNow) ?? "nil")"])
    }
    check("dates: garbage is nil (callers fall back to the raw text)",
          parseDateNorm("not a date") == nil ? [] : ["got \(parseDateNorm("not a date") ?? "nil")"])
    check("dates: impossible days are nil",
          parseDateNorm("31 Feb, 2020 @ 1:00pm") == nil ? [] : ["got \(parseDateNorm("31 Feb, 2020 @ 1:00pm") ?? "nil")"])
    comps.year = 2023; comps.month = 1; comps.day = 5; comps.hour = 12 // a non-leap year
    if let nonLeapNow = Calendar.current.date(from: comps) {
        check("dates: Feb 29 in a year-less non-leap year is nil",
              parseDateNorm("29 Feb @ 12:00pm", now: nonLeapNow) == nil ? [] : ["got \(parseDateNorm("29 Feb @ 12:00pm", now: nonLeapNow) ?? "nil")"])
    }
}

func testSizeRules() {
    check("sizes: \"108 B\" is exact",
          parseSize("108 B")?.bytes == 108 && parseSize("108 B")?.epsilon == 0 ? [] : ["got \(parseSize("108 B").map { "\($0.bytes) eps \($0.epsilon)" } ?? "nil")"])
    check("sizes: \"1.33 KB\" rounds to 1362 with epsilon 6",
          parseSize("1.33 KB")?.bytes == 1362 && parseSize("1.33 KB")?.epsilon == 6 ? [] : ["got \(parseSize("1.33 KB").map { "\($0.bytes) eps \($0.epsilon)" } ?? "nil")"])
    check("sizes: \"8.89 MB\" rounds to 9321841 with epsilon 5243",
          parseSize("8.89 MB")?.bytes == 9321841 && parseSize("8.89 MB")?.epsilon == 5243 ? [] : ["got \(parseSize("8.89 MB").map { "\($0.bytes) eps \($0.epsilon)" } ?? "nil")"])
    check("sizes: \"803.87 KB\" rounds to 823163",
          parseSize("803.87 KB")?.bytes == 823163 ? [] : ["got \(parseSize("803.87 KB").map { "\($0.bytes) eps \($0.epsilon)" } ?? "nil")"])
    check("sizes: units are case-insensitive",
          parseSize("2.00 gb")?.bytes == 2147483648 ? [] : ["got \(parseSize("2.00 gb").map { "\($0.bytes)" } ?? "nil")"])
    check("sizes: garbage is nil", parseSize("lots") == nil ? [] : ["got \(parseSize("lots")?.bytes ?? -1)"])
}

func testLocalPaths() {
    let out = "/tmp/cf-out"
    let good = (try? localPathFor(outDir: out, name: "Nolla_Games_Noita/save00/player.xml")) ?? "nil"
    check("paths: the remote name keeps its path under the out dir",
          good == out + "/Nolla_Games_Noita/save00/player.xml" ? [] : ["got \(good)"])
    check("paths: \"..\" components are refused",
          expectRuntimeThrow { _ = try localPathFor(outDir: out, name: "Nolla_Games_Noita/../../evil.xml") })
    check("paths: absolute names are refused",
          expectRuntimeThrow { _ = try localPathFor(outDir: out, name: "/etc/passwd") })
    check("paths: empty names are refused",
          expectRuntimeThrow { _ = try localPathFor(outDir: out, name: "") })
    check("paths: names ending in / are refused",
          expectRuntimeThrow { _ = try localPathFor(outDir: out, name: "Nolla_Games_Noita/save00/") })
}

func testVDFParsing(_ scratch: String) {
    let names = vdfCloudNames(SAMPLE_VDF, appid: "881100")
    check("vdf: entries are the quoted block keys, in file order; the appid wrapper and scalar keys are excluded",
          names == ["Nolla_Games_Noita/save00/player.xml", "Nolla_Games_Noita/save03/binding.xml",
                    "nf-save00%2Fplayer.xml", "nm-files"]
              ? [] : ["got \(names)"])
    // Escapes inside quoted names (\" and \\) unescape.
    let escVdf = "\"881100\"\n{\n" + "\t\"weird\\\"name.xml\"\n" + "\t{\n\t\t\"size\"\t\t\"1\"\n\t}\n}\n"
    check("vdf: escaped quotes in names unescape",
          vdfCloudNames(escVdf, appid: "881100") == ["weird\"name.xml"] ? [] : ["got \(vdfCloudNames(escVdf, appid: "881100"))"])

    let vdfPath = scratch + "/test-remotecache.vdf"
    do {
        try SAMPLE_VDF.write(toFile: vdfPath, atomically: true, encoding: .utf8)
        let legacy = try offlineNames(appid: "881100", vdfPath: vdfPath, includeNF: false, filter: nil)
        check("offline: nf-* and nm-files are dropped by default",
              legacy == ["Nolla_Games_Noita/save00/player.xml", "Nolla_Games_Noita/save03/binding.xml"]
                  ? [] : ["got \(legacy)"])
        let withNF = try offlineNames(appid: "881100", vdfPath: vdfPath, includeNF: true, filter: nil)
        check("offline: --include-nf keeps NoitaForge's own names", withNF.count == 4 ? [] : ["got \(withNF.count)"])
        let filtered = try offlineNames(appid: "881100", vdfPath: vdfPath, includeNF: false, filter: "save03")
        check("offline: the filter is a case-insensitive substring",
              filtered == ["Nolla_Games_Noita/save03/binding.xml"] ? [] : ["got \(filtered)"])
        let caseFiltered = try offlineNames(appid: "881100", vdfPath: vdfPath, includeNF: false, filter: "PLAYER")
        check("offline: the filter ignores case",
              caseFiltered == ["Nolla_Games_Noita/save00/player.xml"] ? [] : ["got \(caseFiltered)"])
    } catch {
        check("offline: vdf file checks", ["unexpected error: \(error)"])
        return
    }

    // Auto-discovery under a fake HOME: userdata/<steamid>/<appid>/remotecache.vdf
    let fakeHome = scratch + "/fakehome"
    let vdfDir = fakeHome + "/Library/Application Support/Steam/userdata/91936947/881100"
    do {
        try tfm.createDirectory(atPath: vdfDir, withIntermediateDirectories: true)
        try SAMPLE_VDF.write(toFile: vdfDir + "/remotecache.vdf", atomically: true, encoding: .utf8)
        let savedHome = ProcessInfo.processInfo.environment["HOME"]
        setenv("HOME", fakeHome, 1)
        let discovered = try offlineNames(appid: "881100", vdfPath: nil, includeNF: false, filter: nil)
        check("offline: remotecache.vdf is auto-discovered under userdata/<steamid>/<appid>",
              discovered.count == 2 ? [] : ["got \(discovered)"])
        if let h = savedHome { setenv("HOME", h, 1) }
    } catch {
        check("offline: auto-discovery", ["unexpected error: \(error)"])
    }
}

func testSessionVerbs() {
    // A throwaway service: the owner's real "noitaforge-cloudfetch" entry is
    // never read, written or deleted here.
    let testService = "noitaforge-cloudfetch-test-\(ProcessInfo.processInfo.processIdentifier)"
    setenv("NOITAFORGE_CLOUDFETCH_SERVICE", testService, 1)
    _ = keychainDelete() // start clean; status ignored
    check("session: status without an entry says no session",
          sessionStatusText().contains("no session") ? [] : [sessionStatusText()])
    check("session: status exits 0 without an entry",
          runCLI(["noitaforge-cloudfetch", "session", "status"]) == 0 ? [] : ["exit != 0"])
    check("session: set via --cookie stores it",
          runCLI(["noitaforge-cloudfetch", "session", "set", "--cookie", "76561198000000000::TESTTOKEN"]) == 0 ? [] : ["exit != 0"])
    let st = sessionStatusText()
    check("session: status shows present and never the value",
          st.contains("session present") && !st.contains("TESTTOKEN") ? [] : [st])
    check("session: clear removes it",
          runCLI(["noitaforge-cloudfetch", "session", "clear"]) == 0 ? [] : ["exit != 0"])
    check("session: status after clear is no session again",
          sessionStatusText().contains("no session") ? [] : [sessionStatusText()])
    check("session: clear without a session is graceful",
          runCLI(["noitaforge-cloudfetch", "session", "clear"]) == 0 ? [] : ["exit != 0"])
    _ = keychainDelete() // leave no trace
    setenv("NOITAFORGE_CLOUDFETCH_SERVICE", "", 1)
    unsetenv("NOITAFORGE_CLOUDFETCH_SERVICE")
}

func testUsageErrors(_ scratch: String) {
    check("usage: no arguments prints usage, exit 2", runCLI(["noitaforge-cloudfetch"]) == 2 ? [] : ["exit != 2"])
    check("usage: an unknown verb is exit 2", runCLI(["noitaforge-cloudfetch", "frobnicate"]) == 2 ? [] : ["exit != 2"])
    check("usage: a non-numeric appid is exit 2", runCLI(["noitaforge-cloudfetch", "list", "--appid", "abc"]) == 2 ? [] : ["exit != 2"])
    check("usage: an unknown list flag is exit 2", runCLI(["noitaforge-cloudfetch", "list", "--nope"]) == 2 ? [] : ["exit != 2"])
    check("usage: a negative min-delay is exit 2", runCLI(["noitaforge-cloudfetch", "fetch", "--min-delay", "-1"]) == 2 ? [] : ["exit != 2"])

    // No session (throwaway service) and a HOME with no Steam tree: fetch must
    // fail before any network use, and list must fail with a clear message.
    let emptyHome = scratch + "/emptyhome"
    try? tfm.createDirectory(atPath: emptyHome, withIntermediateDirectories: true)
    let savedHome = ProcessInfo.processInfo.environment["HOME"]
    setenv("HOME", emptyHome, 1)
    setenv("NOITAFORGE_CLOUDFETCH_SERVICE", "noitaforge-cloudfetch-test-usage", 1)
    check("usage: fetch without a session is exit 1 (and never reaches the network)",
          runCLI(["noitaforge-cloudfetch", "fetch"]) == 1 ? [] : ["exit != 1"])
    check("usage: list without a session or a local cache is exit 1",
          runCLI(["noitaforge-cloudfetch", "list"]) == 1 ? [] : ["exit != 1"])

    // With a local cache present, list falls back to it automatically.
    let fakeHome = scratch + "/fakehome" // built by testVDFParsing
    if tfm.fileExists(atPath: fakeHome + "/Library/Application Support/Steam/userdata/91936947/881100/remotecache.vdf") {
        setenv("HOME", fakeHome, 1)
        check("usage: list falls back to the local cache when no session exists",
              runCLI(["noitaforge-cloudfetch", "list"]) == 0 ? [] : ["exit != 0"])
        check("usage: list --offline --include-nf works against the cache",
              runCLI(["noitaforge-cloudfetch", "list", "--offline", "--include-nf"]) == 0 ? [] : ["exit != 0"])
    }
    if let h = savedHome { setenv("HOME", h, 1) }
    unsetenv("NOITAFORGE_CLOUDFETCH_SERVICE")
}

func testFixtures(_ repo: String) {
    let fx = repo + "/build/scratch/fixtures"
    guard tfm.fileExists(atPath: fx + "/game_single_page.html") else {
        print("SKIP: fixture pages absent under build/scratch/fixtures (fetch them per docs/STEAM-CLOUD-FETCH.md); the synthetic checks above still ran")
        return
    }
    func load(_ name: String) -> String {
        (try? String(contentsOfFile: fx + "/" + name, encoding: .utf8)) ?? ""
    }

    let single = parseListingPage(load("game_single_page.html"))
    check("fixture single page: two rows", single.rows.count == 2 ? [] : ["got \(single.rows.count)"])
    if single.rows.count == 2 {
        check("fixture single page: names are verbatim, spaces included",
              single.rows[0].name == "My Games/mages_steam/STEINS GATE 0/zht/config.dat"
                  && single.rows[1].name == "My Games/mages_steam/STEINS GATE 0/zht/SAVEDATA.DAT"
                  ? [] : ["got \(single.rows.map { $0.name })"])
        check("fixture single page: the folder column is separate from the name",
              single.rows[0].folder == "WinMyDocuments" ? [] : ["got \"\(single.rows[0].folder)\""])
        check("fixture single page: sizes 108 B and 8.89 MB",
              parseSize(single.rows[0].sizeText)?.bytes == 108
                  && parseSize(single.rows[1].sizeText)?.bytes == 9321841
                  ? [] : ["got \(single.rows.map { $0.sizeText })"])
        check("fixture single page: both dates normalize",
              parseDateNorm(single.rows[0].dateText) == "2020-08-06 23:49"
                  && parseDateNorm(single.rows[1].dateText) == "2020-08-16 20:40"
                  ? [] : ["got \(single.rows.map { $0.dateText })"])
    }
    check("fixture single page: no next anchor", single.nextHref == nil ? [] : ["got \(single.nextHref ?? "")"])

    let p0 = parseListingPage(load("game_multiple_page_0.html"))
    let p1 = parseListingPage(load("game_multiple_page_1.html"))
    check("fixture multi-page: page 0 has two rows and a next link at index=50",
          p0.rows.count == 2 && p0.nextHref?.contains("index=50") == true ? [] : ["rows \(p0.rows.count), next \(p0.nextHref ?? "nil")"])
    check("fixture multi-page: page 1 has two rows and no next link",
          p1.rows.count == 2 && p1.nextHref == nil ? [] : ["rows \(p1.rows.count), next \(p1.nextHref ?? "nil")"])
    let combined = Set(p0.rows.map { $0.name } + p1.rows.map { $0.name })
    check("fixture multi-page: following next yields four unique names",
          combined.count == 4 ? [] : ["got \(combined.count)"])
    check("fixture multi-page: year-less dates normalize",
          p0.rows.allSatisfy { parseDateNorm($0.dateText) != nil } && p1.rows.allSatisfy { parseDateNorm($0.dateText) != nil }
              ? [] : ["an unparseable date slipped through"])

    // The parent remotestorage page (list.html) carries the same table class
    // but "Show Files" rows with four cells: table found, zero file rows.
    let listPage = parseListingPage(load("list.html"))
    check("fixture list.html: the table is found but no file rows parse",
          listPage.tableFound && listPage.rows.isEmpty ? [] : ["tableFound \(listPage.tableFound), rows \(listPage.rows.count)"])
}

// MARK: - login flow tests (mocked transport; no network, no credentials)
//
// The flow runs against a scripted LoginHTTP. The real RSA step runs for real
// against a throwaway 2048-bit public key (generated once during development,
// public half only) served by the mock, so the SPKI builder, the SecKey
// import and the PKCS#1 v1.5 encryption are all exercised offline.

let TEST_RSA_MOD_HEX = "bcb633936433ba33699fbc0541fc91f989cd5f9b5e599c4261836896db471eb64010452d1cbe18dd1126651550282d67d9dd3c87b9f181e04495ab3655e5f2020f25bc7ac86575a215a0c7748909784a1a45e8e32c8fe7840b9ee4973698ea52b30fc8bc9c971737db5861145d973ed3302ea66a545364f2b5f99767e63e91e0675bad5f9aafec7140fb83c03432e3b737ee31a436526391625eee25f3472a42c2b44b32ee27ff5cec5d8e4bff7c4b0c59c1d6968d8b25f3f8b06340d4ff8693f6cf9e9fa637ad8eff3629197bc72d58ca836d423c55e45be474539b7e07daf5f9a9651e1344e03cf14780e028412e5fa5754399614c98aa4473b84bbab04703"
let TEST_RSA_EXP_HEX = "010001"
let TEST_PASSWORD = "SUP3RSECRET"
let TEST_GUARD_CODE = "ab12c"
let TEST_COOKIE = "76561198000000000::TESTCOOKIE"

final class LoginTestRig {
    var calls: [String] = []
    var forms: [[String: String]] = []
    var jar: [String: String] = ["sessionid": "session-id-1"]
    var handler: ((String, String, [String: String]?) throws -> LoginReply)?
    var said: [String] = []
    var sleepCalls: [Double] = []
    var usernamesPrompted = 0
    var passwordsPrompted = 0
    var guardCodesPrompted = 0
    var guardCodeQueue: [String] = [TEST_GUARD_CODE]
    var pollTries = 3
    var password = TEST_PASSWORD
    var promptedUsername = "prompted-user"
    // Guard-choice and QR surfaces.
    var chosenGuardIndex = 0
    var guardChoicesMade = 0
    var qrShown: [String] = []
    // When set, the flow is "cancelled" once this many polls have happened.
    var cancelAfterPolls: Int? = nil
    var pollsSinceStart = 0
    // The debug hook collects the tail instrumentation lines.
    var debugLines: [String] = []

    func deps() -> LoginDeps {
        LoginDeps(
            http: LoginHTTP(
                perform: { method, url, form, _ in
                    self.calls.append("\(method) \(url)")
                    self.forms.append(form ?? [:])
                    if url.contains("PollAuthSessionStatus") { self.pollsSinceStart += 1 }
                    if let handler = self.handler {
                        return try handler(method, url, form)
                    }
                    return try defaultLoginHandler(self)(method, url, form)
                },
                cookie: { name in self.jar[name] },
                cookieNames: { self.jar.keys.sorted() }
            ),
            readUsername: {
                self.usernamesPrompted += 1
                return self.promptedUsername
            },
            readPassword: {
                self.passwordsPrompted += 1
                return self.password
            },
            readGuardCode: {
                self.guardCodesPrompted += 1
                guard self.guardCodesPrompted <= self.guardCodeQueue.count else {
                    throw RuntimeFault("unexpected extra Steam Guard prompt")
                }
                return self.guardCodeQueue[self.guardCodesPrompted - 1]
            },
            say: { self.said.append($0) },
            sleep: { self.sleepCalls.append($0) },
            pollInterval: 0.01,
            pollTries: self.pollTries,
            chooseGuardType: { offers in
                self.guardChoicesMade += 1
                return min(self.chosenGuardIndex, max(0, offers.count - 1))
            },
            showQR: { self.qrShown.append($0) },
            cancelled: { self.cancelAfterPolls.map { self.pollsSinceStart >= $0 } ?? false },
            debug: { self.debugLines.append($0) }
        )
    }

    func callIndex(_ substring: String) -> Int? {
        calls.firstIndex(where: { $0.contains(substring) })
    }

    func countCalls(_ substring: String) -> Int {
        calls.filter { $0.contains(substring) }.count
    }

    // Everything the flow could have leaked: URLs, form values, prompts' output.
    func leakSurface() -> String {
        calls.joined(separator: " ") + " "
            + forms.map { $0.values.joined(separator: " ") }.joined(separator: " ") + " "
            + said.joined(separator: " ")
    }
}

func defaultLoginHandler(_ rig: LoginTestRig) -> (String, String, [String: String]?) throws -> LoginReply {
    return { _, url, _ in
        if url.contains("GetPasswordRSAPublicKey") {
            return LoginReply(status: 200, body: #"{"response":{"publickey_mod":"\#(TEST_RSA_MOD_HEX)","publickey_exp":"\#(TEST_RSA_EXP_HEX)","timestamp":"1770000000"}}"#)
        }
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"requires_twofactor":false,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
        }
        if url.contains("UpdateAuthSessionWithSteamGuardCode") {
            return LoginReply(status: 200, body: #"{"success":true}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"refresh-token-1"}}"#)
        }
        if url.contains("jwt/finalizelogin") {
            rig.jar["steamLoginSecure"] = TEST_COOKIE
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[{"url":"https://steamcommunity.com/transfer","params":{"openid":"op-1"}}]}"#)
        }
        if url.contains("/transfer") {
            return LoginReply(status: 200, body: "{}")
        }
        if url.contains("steamcommunity.com") {
            return LoginReply(status: 200, body: "<html>community seed</html>")
        }
        return LoginReply(status: 404, body: "")
    }
}

func loginOutcome(_ rig: LoginTestRig, username: String? = "testuser") throws -> LoginOutcome {
    return try runLoginFlow(usernameArg: username, deps: rig.deps())
}

func loginError(_ rig: LoginTestRig, username: String? = "testuser") -> String {
    do {
        let outcome = try loginOutcome(rig, username: username)
        return "UNEXPECTED SUCCESS (\(outcome.cookie))"
    } catch let e as RuntimeFault {
        return e.message
    } catch let e as UsageFault {
        return e.message
    } catch {
        return "\(error)"
    }
}

func testLoginHappyPathNoGuard() {
    let rig = LoginTestRig()
    do {
        let outcome = try loginOutcome(rig)
        check("login happy path: the cookie comes back", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
        check("login happy path: the username is echoed", outcome.username == "testuser" ? [] : ["got \(outcome.username)"])
    } catch {
        check("login happy path: the flow completes", ["unexpected error: \(error)"])
        return
    }
    let seedIdx = rig.callIndex("GET https://steamcommunity.com/")
    let rsaIdx = rig.callIndex("GetPasswordRSAPublicKey")
    let beginIdx = rig.callIndex("BeginAuthSessionViaCredentials")
    let pollIdx = rig.callIndex("PollAuthSessionStatus")
    let finIdx = rig.callIndex("jwt/finalizelogin")
    let transferIdx = rig.callIndex("/transfer")
    let ordered = seedIdx != nil && rsaIdx != nil && beginIdx != nil && pollIdx != nil && finIdx != nil && transferIdx != nil
        && seedIdx! < rsaIdx! && rsaIdx! < beginIdx! && beginIdx! < pollIdx! && pollIdx! < finIdx! && finIdx! < transferIdx!
    check("login happy path: the call sequence matches the library flow", ordered ? [] : ["calls: \(rig.calls)"])
    check("login happy path: no Steam Guard prompt when none is required", rig.guardCodesPrompted == 0 ? [] : ["prompted \(rig.guardCodesPrompted) times"])
    if let beginIdx = beginIdx {
        let form = rig.forms[beginIdx]
        check("login happy path: the BeginAuthSession form shape",
              form["account_name"] == "testuser" && form["persistence"] == "1" && form["encryption_timestamp"] == "1770000000"
                  ? [] : ["got \(form.keys.sorted())"])
        let enc = form["encrypted_password"] ?? ""
        check("login happy path: the password travels encrypted, not in the clear",
              !enc.isEmpty && enc != rig.password ? [] : ["encrypted_password missing or equal to the password"])
    }
    if let finIdx = finIdx {
        let form = rig.forms[finIdx]
        check("login happy path: finalizelogin carries nonce, a self-generated sessionid and redir",
              form["nonce"] == "refresh-token-1"
                  && form["sessionid"]?.count == 24
                  && form["sessionid"]?.allSatisfy { "0123456789abcdef".contains($0) } == true
                  && form["sessionid"] != "session-id-1" // ours to make, never the jar's
                  && form["redir"]?.contains("steamcommunity.com/login/home") == true
                  ? [] : ["got \(form.keys.sorted())"])
    }
    if let transferIdx = transferIdx {
        check("login happy path: the transfer redirect carries steamID (the scsd hotfix)",
              rig.forms[transferIdx]["steamID"] == "76561198000000000" ? [] : ["got \(rig.forms[transferIdx])"])
    }
    check("login happy path: the password appears in no URL, form value or prompt output",
          !rig.leakSurface().contains(rig.password) ? [] : ["password leaked into the flow output"])
    check("login happy path: no polling sleep was needed", rig.sleepCalls.isEmpty ? [] : ["slept \(rig.sleepCalls.count) times"])
}

func testLoginGuardPath() {
    let rig = LoginTestRig()
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            // No requires_twofactor flag: the reference tool guards
            // unconditionally, so the flow must prompt for the code.
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig)
        check("login guard path: the flow completes", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("login guard path: the flow completes", ["unexpected error: \(error)"])
        return
    }
    check("login guard path: the code is prompted once", rig.guardCodesPrompted == 1 ? [] : ["prompted \(rig.guardCodesPrompted) times"])
    if let guardIdx = rig.callIndex("UpdateAuthSessionWithSteamGuardCode") {
        let form = rig.forms[guardIdx]
        check("login guard path: the code is uppercased and sent as code_type 3",
              form["code"] == "AB12C" && form["code_type"] == "3" && form["client_id"] == "cid-1" && form["steamid"] == "76561198000000000"
                  ? [] : ["got \(form)"])
    } else {
        check("login guard path: the guard endpoint is called", ["no UpdateAuthSessionWithSteamGuardCode call"])
    }
    check("login guard path: the mobile-app instructions are surfaced",
          rig.said.joined(separator: " ").contains("Steam mobile app") && rig.said.joined(separator: " ").contains("confirm a login")
              ? [] : ["said: \(rig.said)"])
    // The code is legitimately transmitted in the guard POST's form body; what
    // must never carry it is URLs, prompt output or any error message.
    let nonFormSurface = rig.calls.joined(separator: " ") + " " + rig.said.joined(separator: " ")
    check("login guard path: the guard code appears in no URL or prompt output",
          !nonFormSurface.contains(TEST_GUARD_CODE) && !nonFormSurface.contains("AB12C") ? [] : ["guard code leaked"])
}

func testLoginGuardRejected() {
    let rig = LoginTestRig()
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
        }
        if url.contains("UpdateAuthSessionWithSteamGuardCode") {
            return LoginReply(status: 200, body: #"{"success":false,"message":"Invalid code entered"}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    let err = loginError(rig)
    check("login guard rejected: the error names the rejection", err.contains("Steam Guard code rejected") && err.contains("Invalid code entered") ? [] : ["got: \(err)"])
    check("login guard rejected: the code is never in the error", !err.contains(TEST_GUARD_CODE) && !err.contains("AB12C") ? [] : ["got: \(err)"])
    check("login guard rejected: the flow stops before finalize", rig.callIndex("jwt/finalizelogin") == nil ? [] : ["finalize was called"])
    // The 4xx variant maps to the same clear error.
    let rig2 = LoginTestRig()
    rig2.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
        }
        if url.contains("UpdateAuthSessionWithSteamGuardCode") {
            return LoginReply(status: 400, body: "")
        }
        return try defaultLoginHandler(rig2)(method, url, form)
    }
    let err2 = loginError(rig2)
    check("login guard rejected (HTTP 400): the error names the rejection", err2.contains("Steam Guard code rejected") && err2.contains("400") ? [] : ["got: \(err2)"])
}

func testLoginBadCredentials() {
    let rig = LoginTestRig()
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":false,"message":"The account credentials provided are incorrect"}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    let err = loginError(rig)
    check("login bad credentials: the Steam message surfaces", err.contains("login failed") && err.contains("credentials") ? [] : ["got: \(err)"])
    check("login bad credentials: the password is never in the error", !err.contains(rig.password) ? [] : ["got: \(err)"])
    let rig2 = LoginTestRig()
    rig2.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 401, body: "")
        }
        return try defaultLoginHandler(rig2)(method, url, form)
    }
    let err2 = loginError(rig2)
    check("login bad credentials (HTTP 401): the error is clear", err2.contains("login failed") && err2.contains("401") ? [] : ["got: \(err2)"])
}

func testLoginCaptcha() {
    let rig = LoginTestRig()
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"captcha_needed":true,"response":null}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    let err = loginError(rig)
    check("login captcha: the error explains and offers the fallback", err.contains("captcha") && err.contains("session set") ? [] : ["got: \(err)"])
}

func testLoginDrift() {
    // A non-JSON BeginAuthSession response (Valve changed the endpoint).
    let rig = LoginTestRig()
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: "<!DOCTYPE html><html><body>Valve changed things</body></html>")
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    let err = loginError(rig)
    check("login drift (non-JSON): the fallback message is exact",
          err.contains("login flow drifted; use 'session set' with a pasted cookie") ? [] : ["got: \(err)"])
    // A finalize without transfer_info.
    let rig2 = LoginTestRig()
    rig2.handler = { method, url, form in
        if url.contains("jwt/finalizelogin") {
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000"}"#)
        }
        return try defaultLoginHandler(rig2)(method, url, form)
    }
    let err2 = loginError(rig2)
    check("login drift (no transfer_info): the fallback message is exact",
          err2.contains("login flow drifted; use 'session set' with a pasted cookie") ? [] : ["got: \(err2)"])
    // A completed login with no cookie in the jar AND no access token for
    // the fallback chain (the refresh token is not a JWT): the drift error
    // must still surface, naming both attempts.
    let rig3 = LoginTestRig()
    rig3.handler = { method, url, form in
        if url.contains("jwt/finalizelogin") {
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[]}"#)
        }
        return try defaultLoginHandler(rig3)(method, url, form)
    }
    let err3 = loginError(rig3)
    check("login drift (no cookie, no fallback): the fallback message is exact",
          err3.contains("finalized neither via finalizelogin nor via the access-token chain") && err3.contains("login flow drifted; use 'session set' with a pasted cookie") ? [] : ["got: \(err3)"])
}

func testLoginPollTimeout() {
    let rig = LoginTestRig()
    rig.pollTries = 3
    rig.handler = { method, url, form in
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{}}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    let err = loginError(rig)
    check("login poll timeout: the error is clear", err.contains("timed out") ? [] : ["got: \(err)"])
    check("login poll timeout: it polled exactly pollTries times", rig.countCalls("PollAuthSessionStatus") == 3 ? [] : ["polled \(rig.countCalls("PollAuthSessionStatus")) times"])
    check("login poll timeout: it waited between polls", rig.sleepCalls.count == 3 ? [] : ["slept \(rig.sleepCalls.count) times"])
}

func testLoginRSARetry() {
    let rig = LoginTestRig()
    var rsaAttempts = 0
    rig.handler = { method, url, form in
        if url.contains("GetPasswordRSAPublicKey") {
            rsaAttempts += 1
            if rsaAttempts < 3 {
                // Steam's known 200-with-empty-response behaviour (scsd hotfix).
                return LoginReply(status: 200, body: #"{"response":{}}"#)
            }
            return LoginReply(status: 200, body: #"{"response":{"publickey_mod":"\#(TEST_RSA_MOD_HEX)","publickey_exp":"\#(TEST_RSA_EXP_HEX)","timestamp":"1770000000"}}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig)
        check("login RSA retry: an empty response retries and the flow recovers",
              outcome.cookie == TEST_COOKIE && rsaAttempts == 3 ? [] : ["cookie \(outcome.cookie), attempts \(rsaAttempts)"])
        check("login RSA retry: exactly three key requests", rig.countCalls("GetPasswordRSAPublicKey") == 3 ? [] : ["\(rig.countCalls("GetPasswordRSAPublicKey")) calls"])
    } catch {
        check("login RSA retry: an empty response retries and the flow recovers", ["unexpected error: \(error)"])
    }
}

func testLoginPrompts() {
    let rig = LoginTestRig()
    do {
        let outcome = try loginOutcome(rig, username: nil)
        check("login prompts: the username prompt is used when no argv name", outcome.username == "prompted-user" && rig.usernamesPrompted == 1 ? [] : ["got \(outcome.username), prompted \(rig.usernamesPrompted)"])
        check("login prompts: the password prompt is used exactly once", rig.passwordsPrompted == 1 ? [] : ["prompted \(rig.passwordsPrompted) times"])
    } catch {
        check("login prompts: the username prompt is used when no argv name", ["unexpected error: \(error)"])
    }
    // Empty inputs are usage errors, and neither leaks anything.
    let rig2 = LoginTestRig()
    rig2.password = ""
    let err2 = loginError(rig2)
    check("login prompts: an empty password is a usage error", err2.contains("empty password") ? [] : ["got: \(err2)"])
    let rig3 = LoginTestRig()
    rig3.promptedUsername = "  "
    let err3 = loginError(rig3, username: "")
    check("login prompts: an empty username is a usage error", err3.contains("empty username") ? [] : ["got: \(err3)"])
}

func testLoginPasswordNeverLeaked() {
    // Sweep every failure path with a distinctive password and assert it shows
    // up in no error message, prompt output, URL or form value.
    var failures: [String] = []
    func sweep(_ label: String, _ configure: (LoginTestRig) -> Void) {
        let rig = LoginTestRig()
        configure(rig)
        let err = loginError(rig)
        let surface = err + " " + rig.leakSurface()
        if surface.contains(TEST_PASSWORD) { failures.append(label) }
    }
    sweep("bad credentials") { rig in
        rig.handler = { method, url, form in
            if url.contains("BeginAuthSessionViaCredentials") {
                return LoginReply(status: 200, body: #"{"success":false,"message":"incorrect"}"#)
            }
            return try defaultLoginHandler(rig)(method, url, form)
        }
    }
    sweep("guard rejected") { rig in
        rig.handler = { method, url, form in
            if url.contains("BeginAuthSessionViaCredentials") {
                return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
            }
            if url.contains("UpdateAuthSessionWithSteamGuardCode") {
                return LoginReply(status: 200, body: #"{"success":false,"message":"nope"}"#)
            }
            return try defaultLoginHandler(rig)(method, url, form)
        }
    }
    sweep("drift") { rig in
        rig.handler = { method, url, form in
            if url.contains("BeginAuthSessionViaCredentials") {
                return LoginReply(status: 500, body: "boom")
            }
            return try defaultLoginHandler(rig)(method, url, form)
        }
    }
    sweep("poll timeout") { rig in
        rig.handler = { method, url, form in
            if url.contains("PollAuthSessionStatus") {
                return LoginReply(status: 200, body: #"{"response":{}}"#)
            }
            return try defaultLoginHandler(rig)(method, url, form)
        }
    }
    check("login: the password never leaks on any failure path", failures.isEmpty ? [] : failures)
}

func testLoginUsageErrors() {
    check("usage: login rejects flags (the password is never an option)",
          runCLI(["noitaforge-cloudfetch", "login", "--password", "x"]) == 2 ? [] : ["exit != 2"])
    check("usage: login rejects a second username",
          runCLI(["noitaforge-cloudfetch", "login", "a", "b"]) == 2 ? [] : ["exit != 2"])
}

func testLoginKeychainWiring(_ scratch: String) {
    // The storage half of cmdLogin: the flow's cookie lands in the Keychain
    // exactly like session set does (throwaway service), and status reports
    // it without ever printing the value.
    let testService = "noitaforge-cloudfetch-test-login-\(ProcessInfo.processInfo.processIdentifier)"
    setenv("NOITAFORGE_CLOUDFETCH_SERVICE", testService, 1)
    _ = keychainDelete()
    let rig = LoginTestRig()
    do {
        let outcome = try loginOutcome(rig)
        try keychainSave(outcome.cookie)
        let st = sessionStatusText()
        check("login keychain wiring: the session is stored and reported present",
              st.contains("session present") ? [] : ["got: \(st)"])
        check("login keychain wiring: status never prints the cookie",
              !st.contains(TEST_COOKIE) ? [] : ["got: \(st)"])
    } catch {
        check("login keychain wiring: the session is stored and reported present", ["unexpected error: \(error)"])
    }
    _ = keychainDelete() // leave no trace
    unsetenv("NOITAFORGE_CLOUDFETCH_SERVICE")
}

func testRSAHelpers() {
    check("rsa: hexToBytes decodes (and pads odd-length) hex",
          hexToBytes("010001") == Data([0x01, 0x00, 0x01]) && hexToBytes("f") == Data([0x0f]) ? [] : ["got unexpected bytes"])
    check("rsa: hexToBytes refuses garbage", hexToBytes("zz") == nil ? [] : ["got bytes"])
    // The SPKI for the test key must import and encrypt: the happy-path flow
    // above already proves it end to end; here we pin the deterministic parts.
    guard let mod = hexToBytes(TEST_RSA_MOD_HEX), let exp = hexToBytes(TEST_RSA_EXP_HEX) else {
        check("rsa: the test key decodes", ["the embedded test key hex is broken"])
        return
    }
    let spki = rsaPublicKeySPKIData(modulus: mod, exponent: exp)
    check("rsa: the SPKI starts with the SEQUENCE + rsaEncryption algorithm",
          spki.count > 20 && spki[0] == 0x30 && spki[4] == 0x30 && spki[5] == 0x0D
              && spki[6] == 0x06 && spki[7] == 0x09 ? [] : ["got \(spki.prefix(8).map { String(format: "%02x", $0) }.joined())"])
    let sizeBits = (mod.count - 1) * 8 + (8 - mod.first!.leadingZeroBitCount)
    check("rsa: the size bits come out at 2048 for the test key", sizeBits == 2048 ? [] : ["got \(sizeBits)"])
    do {
        let cipher = try rsaEncryptPKCS1(spkData: spki, sizeBits: sizeBits, message: Data("probe".utf8))
        check("rsa: PKCS#1 v1.5 encryption yields modulus-sized output", cipher.count == 256 ? [] : ["got \(cipher.count) bytes"])
    } catch {
        check("rsa: PKCS#1 v1.5 encryption yields modulus-sized output", ["unexpected error: \(error)"])
    }
}

// MARK: - import verb tests (offline: fake save root in the approved temp dir,
// fake fetched tree under build/scratch; the import guards refuse repo trees,
// so the fake save root cannot live under build/)

func importError(_ opts: ImportOpts) -> String? {
    do {
        try runImport(opts)
        return nil
    } catch let e as RuntimeFault {
        return e.message
    } catch let e as UsageFault {
        return e.message
    } catch {
        return "\(error)"
    }
}

func testImport(_ scratch: String) {
    check("usage: import rejects unknown flags", runCLI(["noitaforge-cloudfetch", "import", "--bogus"]) == 2 ? [] : ["exit != 2"])

    let tempBase = NSTemporaryDirectory() + "noitaforge-cloudfetch-test-\(ProcessInfo.processInfo.processIdentifier)"
    let saveRootBase = tempBase + "/saves"
    let snapshotsDir = tempBase + "/Library/Application Support/noitaforge/snapshots"
    try? fm.removeItem(atPath: tempBase)

    // Save and restore the env the import resolves through.
    let savedHome = ProcessInfo.processInfo.environment["HOME"]
    let savedSave = ProcessInfo.processInfo.environment["NOITAFORGE_SAVE"]
    let savedGame = ProcessInfo.processInfo.environment["NOITAFORGE_GAME_DIR"]
    setenv("HOME", tempBase, 1)
    setenv("NOITAFORGE_SAVE", saveRootBase + "/default", 1)
    unsetenv("NOITAFORGE_GAME_DIR")

    func contents(_ p: String) -> String? {
        try? String(contentsOfFile: p, encoding: .utf8)
    }
    func write(_ p: String, _ s: String) {
        let u = URL(fileURLWithPath: p)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(s.utf8).write(to: u)
    }
    // A fetched tree with the given files plus a matching manifest.
    func makeTree(_ dir: String, files: [String: String], shaOverride: [String: String] = [:], skipManifest: Bool = false) {
        for (rel, body) in files {
            write(dir + "/" + rel, body)
        }
        guard !skipManifest else { return }
        var manifest = ""
        for (rel, body) in files {
            let sha = shaOverride[rel] ?? sha256Hex(Data(body.utf8))
            manifest += "\(rel)\t\(body.utf8.count)\t2020-08-06 23:49\t\(sha)\n"
        }
        write(dir + "/cloudfetch-manifest.txt", manifest)
    }

    // A. Happy path: a new slot, no existing save.
    let treeA = scratch + "/import-a/fetched"
    let saveA = tempBase + "/save-a"
    makeTree(treeA, files: ["Nolla_Games_Noita/save03/stats.xml": "STATS-V3"])
    setenv("NOITAFORGE_SAVE", saveA, 1)
    let errA = importError(ImportOpts(from: treeA))
    check("import: happy path writes the fetched tree into the save root",
          errA == nil && contents(saveA + "/save03/stats.xml") == "STATS-V3" ? [] : ["err: \(errA ?? "nil")"])
    check("import: no snapshot when there is no existing save",
          !FileManager.default.fileExists(atPath: snapshotsDir) ? [] : ["a snapshot dir appeared"])

    // B. An existing slot is refused without --force, and nothing is written.
    let treeB = scratch + "/import-b/fetched"
    let saveB = tempBase + "/save-b"
    makeTree(treeB, files: ["Nolla_Games_Noita/save00/player.xml": "CLOUD-PLAYER", "Nolla_Games_Noita/save03/stats.xml": "STATS-V3"])
    write(saveB + "/save00/player.xml", "CURRENT-LOCAL")
    setenv("NOITAFORGE_SAVE", saveB, 1)
    let errB = importError(ImportOpts(from: treeB))
    check("import: an existing slot is refused without --force",
          errB?.contains("save00") == true && errB?.contains("--force") == true ? [] : ["got: \(errB ?? "nil")"])
    check("import: a refusal writes nothing and snapshots nothing",
          contents(saveB + "/save00/player.xml") == "CURRENT-LOCAL" && !FileManager.default.fileExists(atPath: saveB + "/save03")
              && !FileManager.default.fileExists(atPath: snapshotsDir) ? [] : ["state changed"])

    // C. --force overwrites, but only after a snapshot of the old save.
    let saveC = tempBase + "/save-c"
    write(saveC + "/save00/player.xml", "CURRENT-LOCAL-C")
    setenv("NOITAFORGE_SAVE", saveC, 1)
    let errC = importError(ImportOpts(from: treeB, force: true))
    let snapEntries = (try? FileManager.default.contentsOfDirectory(atPath: snapshotsDir)) ?? []
    let snapHoldsOld = snapEntries.contains { contents(snapshotsDir + "/" + $0 + "/save00/player.xml") == "CURRENT-LOCAL-C" }
    check("import: --force overwrites the existing slot",
          errC == nil && contents(saveC + "/save00/player.xml") == "CLOUD-PLAYER" && contents(saveC + "/save03/stats.xml") == "STATS-V3"
              ? [] : ["err: \(errC ?? "nil")"])
    check("import: --force snapshots the old save first (save-snapshot's rule)",
          snapEntries.count == 1 && snapEntries[0].hasPrefix("pre-import-") && snapHoldsOld ? [] : ["snapshots: \(snapEntries)"])

    // D. A sha256 mismatch refuses the import.
    let treeD = scratch + "/import-d/fetched"
    let saveD = tempBase + "/save-d"
    makeTree(treeD, files: ["Nolla_Games_Noita/save03/stats.xml": "STATS-V3"], shaOverride: ["Nolla_Games_Noita/save03/stats.xml": String(repeating: "0", count: 64)])
    setenv("NOITAFORGE_SAVE", saveD, 1)
    let errD = importError(ImportOpts(from: treeD))
    check("import: a sha256 mismatch refuses the import",
          errD?.contains("sha256 mismatch") == true && !FileManager.default.fileExists(atPath: saveD) ? [] : ["err: \(errD ?? "nil")"])

    // E. A file with no manifest entry refuses the import.
    let treeE = scratch + "/import-e/fetched"
    let saveE = tempBase + "/save-e"
    makeTree(treeE, files: ["Nolla_Games_Noita/save03/stats.xml": "STATS-V3"])
    write(treeE + "/Nolla_Games_Noita/save03/extra.xml", "NOT-IN-MANIFEST")
    setenv("NOITAFORGE_SAVE", saveE, 1)
    let errE = importError(ImportOpts(from: treeE))
    check("import: a file with no manifest entry refuses the import",
          errE?.contains("no manifest entry") == true && !FileManager.default.fileExists(atPath: saveE) ? [] : ["err: \(errE ?? "nil")"])

    // F. A missing manifest refuses the import.
    let treeF = scratch + "/import-f/fetched"
    let saveF = tempBase + "/save-f"
    makeTree(treeF, files: ["Nolla_Games_Noita/save03/stats.xml": "STATS-V3"], skipManifest: true)
    setenv("NOITAFORGE_SAVE", saveF, 1)
    let errF = importError(ImportOpts(from: treeF))
    check("import: a missing manifest refuses the import",
          errF?.contains("no cloudfetch-manifest.txt") == true && !FileManager.default.fileExists(atPath: saveF) ? [] : ["err: \(errF ?? "nil")"])

    // G. A symlink in the fetched tree is refused (path safety).
    let treeG = scratch + "/import-g/fetched"
    let saveG = tempBase + "/save-g"
    makeTree(treeG, files: ["Nolla_Games_Noita/save03/stats.xml": "STATS-V3"])
    try? FileManager.default.createSymbolicLink(atPath: treeG + "/Nolla_Games_Noita/save03/escape.xml", withDestinationPath: "/etc/passwd")
    setenv("NOITAFORGE_SAVE", saveG, 1)
    let errG = importError(ImportOpts(from: treeG))
    check("import: a symlink in the fetched tree is refused",
          errG?.contains("refusing a symlink") == true && !FileManager.default.fileExists(atPath: saveG) ? [] : ["err: \(errG ?? "nil")"])

    // H. --dry-run prints the plan and writes nothing.
    let treeH = scratch + "/import-h/fetched"
    let saveH = tempBase + "/save-h"
    makeTree(treeH, files: ["Nolla_Games_Noita/save00/player.xml": "CLOUD-PLAYER", "Nolla_Games_Noita/save03/stats.xml": "STATS-V3"])
    write(saveH + "/save00/player.xml", "CURRENT-LOCAL-H")
    setenv("NOITAFORGE_SAVE", saveH, 1)
    let snapsBeforeH = (try? FileManager.default.contentsOfDirectory(atPath: snapshotsDir))?.count ?? 0
    let errH = importError(ImportOpts(from: treeH, dryRun: true))
    let snapsAfterH = (try? FileManager.default.contentsOfDirectory(atPath: snapshotsDir))?.count ?? 0
    check("import: --dry-run writes nothing",
          errH == nil && contents(saveH + "/save00/player.xml") == "CURRENT-LOCAL-H" && !FileManager.default.fileExists(atPath: saveH + "/save03")
              && snapsAfterH == snapsBeforeH ? [] : ["err: \(errH ?? "nil")"])

    // I. The save root may never be the repo tree (absolute refusal).
    setenv("NOITAFORGE_SAVE", scratch + "/import-repo-save", 1)
    let errI = importError(ImportOpts(from: treeA))
    check("import: a save root inside the repo tree is refused",
          errI?.contains("repo tree") == true && !FileManager.default.fileExists(atPath: scratch + "/import-repo-save") ? [] : ["err: \(errI ?? "nil")"])

    // J. The save root may never be inside the game dir (absolute refusal).
    setenv("NOITAFORGE_GAME_DIR", tempBase + "/game", 1)
    setenv("NOITAFORGE_SAVE", tempBase + "/game/saves", 1)
    let errJ = importError(ImportOpts(from: treeA))
    check("import: a save root inside the game dir is refused",
          errJ?.contains("game directory") == true ? [] : ["err: \(errJ ?? "nil")"])

    // Restore the env and clean the temp area.
    if let h = savedHome { setenv("HOME", h, 1) } else { unsetenv("HOME") }
    if let v = savedSave { setenv("NOITAFORGE_SAVE", v, 1) } else { unsetenv("NOITAFORGE_SAVE") }
    if let v = savedGame { setenv("NOITAFORGE_GAME_DIR", v, 1) } else { unsetenv("NOITAFORGE_GAME_DIR") }
    try? fm.removeItem(atPath: tempBase)
}

// MARK: - adaptive guard tests (the owner's "no code" blocker)
//
// The begin response's allowed_confirmations decides what the owner has to
// do: type a code (authenticator/email), approve in the Steam app (nothing to
// type), or choose when several guards are offered. Plus the sessionid fix:
// finalize makes its own, so a missing steamcommunity.com sessionid cookie
// can never break a login again.

func planDescription(_ p: GuardPlan) -> String {
    switch p {
    case .noGuard: return "noGuard"
    case .code(let o): return "code(\(o.type))"
    case .approval(let l): return "approval(\(l.count))"
    case .choice(let l): return "choice(\(l.count))"
    }
}

func testAdaptiveGuard() {
    func offers(_ types: [Int]) -> [GuardOffer] { types.map { GuardOffer(type: $0, message: nil) } }

    // --- classification units (the node-steam-session rules) ---
    let cases: [([Int], String)] = [
        ([], "noGuard"),
        ([1], "noGuard"),     // None: no guard at all
        ([6], "noGuard"),     // MachineToken rides along, it is not an action
        ([3], "code(3)"),     // authenticator code
        ([2], "code(2)"),     // email code
        ([4], "approval(1)"), // approve in the app: the owner's case
        ([5], "approval(1)"), // approve via email
        ([3, 4], "choice(2)"), // code + confirmation: pick one
        ([2, 3], "choice(2)"), // email + authenticator: pick one
        ([4, 5], "approval(2)"), // both confirmations: no choice; either approval completes
        ([9], "approval(1)"), // unknown type: wait safely, never brick
        ([1, 3], "code(3)"),  // None + code: the code is the action
    ]
    for (types, want) in cases {
        let got = planDescription(classifyGuardPlan(offers(types)))
        check("guard classification: \(types) -> \(want)", got == want ? [] : ["got \(got)"])
    }

    // --- parsing allowed_confirmations (nested shape, string type, message) ---
    let json = parseJSON(#"{"response":{"allowed_confirmations":[{"confirmation_type":4,"associated_message":"Sign in from NoitaForge"},{"confirmation_type":"3"}]}}"#)!
    let parsed = parseAllowedConfirmations(json)
    check("guard parse: nested allowed_confirmations with message and string type",
          parsed.count == 2 && parsed[0].type == 4 && parsed[0].message == "Sign in from NoitaForge" && parsed[1].type == 3 && parsed[1].message == nil
              ? [] : ["got \(parsed.map { "\($0.type):\($0.message ?? "nil")" })"])
    check("guard parse: a missing allowed_confirmations is empty (the drift fallback)",
          parseAllowedConfirmations(parseJSON(#"{"response":{"client_id":"1"}}"#)!).isEmpty ? [] : ["not empty"])

    // --- the approval-only flow: no code prompt at all (the owner's case) ---
    let rig = LoginTestRig()
    rig.jar = [:] // no sessionid cookie anywhere either; finalize must still work
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"requires_twofactor":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":4,"associated_message":"Sign in request from NoitaForge"}]}}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig)
        check("guard approval path: the flow completes without any code prompt",
              outcome.cookie == TEST_COOKIE && rig.guardCodesPrompted == 0 ? [] : ["cookie \(outcome.cookie), prompted \(rig.guardCodesPrompted) times"])
    } catch {
        check("guard approval path: the flow completes without any code prompt", ["unexpected error: \(error)"])
    }
    check("guard approval path: the guard endpoint is never called",
          rig.callIndex("UpdateAuthSessionWithSteamGuardCode") == nil ? [] : ["it was called"])
    check("guard approval path: the approval instruction (with Steam's message) is surfaced",
          rig.said.joined(separator: " ").contains("approve the sign-in request") && rig.said.joined(separator: " ").contains("Sign in request from NoitaForge")
              ? [] : ["said: \(rig.said)"])

    // --- the email-code path (code_type 2, new) ---
    let rig2 = LoginTestRig()
    rig2.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":2,"associated_message":"g mail.com"}]}}"#)
        }
        return try defaultLoginHandler(rig2)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig2)
        check("guard email path: the flow completes", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("guard email path: the flow completes", ["unexpected error: \(error)"])
    }
    if let guardIdx = rig2.callIndex("UpdateAuthSessionWithSteamGuardCode") {
        check("guard email path: the code is sent as code_type 2",
              rig2.forms[guardIdx]["code_type"] == "2" ? [] : ["got \(rig2.forms[guardIdx])"])
    } else {
        check("guard email path: the code is sent as code_type 2", ["no guard call"])
    }
    check("guard email path: the email instruction is surfaced",
          rig2.said.joined(separator: " ").contains("code to your email") && rig2.said.joined(separator: " ").contains("g mail.com")
              ? [] : ["said: \(rig2.said)"])

    // --- the TOTP path keeps its old shape (code_type 3) ---
    let rig3 = LoginTestRig()
    rig3.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":3}]}}"#)
        }
        return try defaultLoginHandler(rig3)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig3)
        check("guard totp path: the flow completes", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("guard totp path: the flow completes", ["unexpected error: \(error)"])
    }
    if let guardIdx = rig3.callIndex("UpdateAuthSessionWithSteamGuardCode") {
        check("guard totp path: the code is sent as code_type 3",
              rig3.forms[guardIdx]["code_type"] == "3" && rig3.forms[guardIdx]["code"] == "AB12C" ? [] : ["got \(rig3.forms[guardIdx])"])
    } else {
        check("guard totp path: the code is sent as code_type 3", ["no guard call"])
    }

    // --- the choice path: both directions ---
    let rig4 = LoginTestRig()
    rig4.chosenGuardIndex = 0 // the code offer
    rig4.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":3},{"confirmation_type":4}]}}"#)
        }
        return try defaultLoginHandler(rig4)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig4)
        check("guard choice path (code picked): the flow completes", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("guard choice path (code picked): the flow completes", ["unexpected error: \(error)"])
    }
    check("guard choice path (code picked): the chooser fired once and the code was submitted",
          rig4.guardChoicesMade == 1 && rig4.guardCodesPrompted == 1 && rig4.callIndex("UpdateAuthSessionWithSteamGuardCode") != nil
              ? [] : ["choices \(rig4.guardChoicesMade), prompts \(rig4.guardCodesPrompted)"])
    let rig5 = LoginTestRig()
    rig5.chosenGuardIndex = 1 // the confirmation offer
    rig5.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":3},{"confirmation_type":4}]}}"#)
        }
        return try defaultLoginHandler(rig5)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig5)
        check("guard choice path (approval picked): the flow completes without a prompt",
              outcome.cookie == TEST_COOKIE && rig5.guardCodesPrompted == 0 ? [] : ["prompted \(rig5.guardCodesPrompted) times"])
    } catch {
        check("guard choice path (approval picked): the flow completes without a prompt", ["unexpected error: \(error)"])
    }
    check("guard choice path (approval picked): the chooser fired once",
          rig5.guardChoicesMade == 1 ? [] : ["choices \(rig5.guardChoicesMade)"])

    // --- the drift fallback: no allowed_confirmations means the old rules ---
    let rig6 = LoginTestRig()
    rig6.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            // requires_twofactor true but no allowed_confirmations (drift):
            // the old unconditional TOTP prompt must still fire.
            return LoginReply(status: 200, body: #"{"success":true,"requires_twofactor":true,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
        }
        return try defaultLoginHandler(rig6)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig6)
        check("guard drift fallback: requires_twofactor without allowed_confirmations still prompts",
              outcome.cookie == TEST_COOKIE && rig6.guardCodesPrompted == 1 ? [] : ["prompted \(rig6.guardCodesPrompted) times"])
    } catch {
        check("guard drift fallback: requires_twofactor without allowed_confirmations still prompts", ["unexpected error: \(error)"])
    }

    // --- the sessionid fix: finalize works with no sessionid cookie anywhere ---
    let rig7 = LoginTestRig()
    rig7.jar = [:]
    let rig8 = LoginTestRig()
    rig8.jar = [:]
    do {
        let o7 = try loginOutcome(rig7)
        let o8 = try loginOutcome(rig8)
        check("sessionid: finalize works with no sessionid cookie in the jar",
              o7.cookie == TEST_COOKIE && o8.cookie == TEST_COOKIE ? [] : ["got \(o7.cookie) / \(o8.cookie)"])
    } catch {
        check("sessionid: finalize works with no sessionid cookie in the jar", ["unexpected error: \(error)"])
    }
    let sid7 = rig7.forms.first(where: { $0["nonce"] != nil })?["sessionid"]
    let sid8 = rig8.forms.first(where: { $0["nonce"] != nil })?["sessionid"]
    check("sessionid: the finalize sessionid is a fresh random 24-hex string per run",
          sid7?.count == 24 && sid7?.allSatisfy { "0123456789abcdef".contains($0) } == true
              && sid8?.count == 24 && sid7 != sid8
              ? [] : ["got \(sid7 ?? "nil") / \(sid8 ?? "nil")"])
}

// MARK: - QR login tests (mocked transport; no network, no credentials)

func testQRLogin() {
    // --- happy path: start, scan, rotated challenge, approve ---
    let rig = LoginTestRig()
    rig.jar = [:]
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001","interval":0.01,"allowed_confirmations":[{"confirmation_type":4}]}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            if rig.pollsSinceStart == 1 {
                // scanned but not approved yet, and the challenge rotated
                return LoginReply(status: 200, body: #"{"response":{"new_client_id":"9002","new_challenge_url":"https://s.team/q/1/9002","had_remote_interaction":true}}"#)
            }
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"refresh-qr-1","access_token":"access-qr-1","account_name":"qr-user","had_remote_interaction":true}}"#)
        }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    do {
        let outcome = try runQRLoginFlow(deps: rig.deps())
        check("qr: the cookie comes back through the shared finalize tail", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
        check("qr: the account name surfaces when the poll carries it", outcome.username == "qr-user" ? [] : ["got \(outcome.username)"])
    } catch {
        check("qr: the cookie comes back through the shared finalize tail", ["unexpected error: \(error)"])
    }
    check("qr: nothing was prompted (no username, no password, no code)",
          rig.usernamesPrompted == 0 && rig.passwordsPrompted == 0 && rig.guardCodesPrompted == 0 ? [] : ["prompted"])
    check("qr: the challenge URLs were rendered (initial + the rotated one)",
          rig.qrShown == ["https://s.team/q/1/9001", "https://s.team/q/1/9002"] ? [] : ["got \(rig.qrShown)"])
    check("qr: the request_id is never rendered into the QR output",
          !rig.qrShown.joined(separator: " ").contains("rid-qr") ? [] : ["the request_id leaked"])
    let pollForms = rig.forms.filter { $0["request_id"] != nil }
    check("qr: the poll follows the rotated client id",
          pollForms.count >= 2 && pollForms[0]["client_id"] == "9001" && pollForms[1]["client_id"] == "9002" ? [] : ["got \(pollForms)"])
    check("qr: the scan, approval and security instructions are surfaced",
          rig.said.joined(separator: " ").contains("scan THIS code") && rig.said.joined(separator: " ").contains("approve the login in the app now") && rig.said.joined(separator: " ").contains("only approve a QR this tool just showed you")
              ? [] : ["said: \(rig.said)"])
    check("qr: the finalize tail ran with the QR refresh token as the nonce",
          rig.forms.first(where: { $0["nonce"] != nil })?["nonce"] == "refresh-qr-1" ? [] : ["no finalize form with the QR nonce"])

    // --- timeout ---
    let rig2 = LoginTestRig()
    rig2.pollTries = 2
    rig2.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001"}}"#)
        }
        if url.contains("PollAuthSessionStatus") { return LoginReply(status: 200, body: #"{"response":{}}"#) }
        return try defaultLoginHandler(rig2)(method, url, form)
    }
    var err = ""
    do { _ = try runQRLoginFlow(deps: rig2.deps()); err = "UNEXPECTED SUCCESS" } catch let e as RuntimeFault { err = e.message } catch { err = "\(error)" }
    check("qr: timeout surfaces a clear error", err.contains("timed out waiting for the QR approval") ? [] : ["got: \(err)"])

    // --- cancel stops the flow before any poll ---
    let rig3 = LoginTestRig()
    rig3.cancelAfterPolls = 0
    rig3.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001"}}"#)
        }
        return try defaultLoginHandler(rig3)(method, url, form)
    }
    do {
        _ = try runQRLoginFlow(deps: rig3.deps())
        check("qr: cancel stops the flow", ["no fault thrown"])
    } catch is LoginCancelledFault {
        check("qr: cancel stops the flow", [])
    } catch {
        check("qr: cancel stops the flow", ["wrong fault: \(error)"])
    }
    check("qr: cancel stops the flow before any poll", rig3.pollsSinceStart == 0 ? [] : ["polled \(rig3.pollsSinceStart) times"])

    // --- a failed begin surfaces the drift fallback ---
    let rig4 = LoginTestRig()
    rig4.handler = { _, url, _ in
        if url.contains("BeginAuthSessionViaQR") { return LoginReply(status: 500, body: "") }
        return LoginReply(status: 404, body: "")
    }
    var err4 = ""
    do { _ = try runQRLoginFlow(deps: rig4.deps()); err4 = "UNEXPECTED SUCCESS" } catch let e as RuntimeFault { err4 = e.message } catch { err4 = "\(error)" }
    check("qr: a failed begin surfaces the drift fallback", err4.contains(LOGIN_DRIFT) ? [] : ["got: \(err4)"])

    // --- a begin without a challenge URL is a drift error ---
    let rig5 = LoginTestRig()
    rig5.handler = { _, url, _ in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr"}}"#)
        }
        return LoginReply(status: 404, body: "")
    }
    var err5 = ""
    do { _ = try runQRLoginFlow(deps: rig5.deps()); err5 = "UNEXPECTED SUCCESS" } catch let e as RuntimeFault { err5 = e.message } catch { err5 = "\(error)" }
    check("qr: a begin without a challenge URL is a drift error",
          err5.contains("BeginAuthSessionViaQR returned no session") && err5.contains(LOGIN_DRIFT) ? [] : ["got: \(err5)"])
}

// MARK: - QR token-to-cookie chain tests (the owner's live tail failure)
//
// The reference (node-steam-session) pairs QR with the MobileApp platform and
// converts the session to web cookies via getWebCookies' access-token branch:
// steamLoginSecure = encodeURIComponent(steamid||accessToken). It never
// finalizelogs a QR session, and the owner's live run confirmed finalizelogin
// yields no cookie for a QR token. These tests pin the fallback chain.

func b64urlNoPad(_ s: String) -> String {
    var d = Data(s.utf8).base64EncodedString()
    d = d.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    d = d.replacingOccurrences(of: "=", with: "")
    return d
}

func syntheticJWT(sub: String) -> String {
    return "hdr." + b64urlNoPad("{\"sub\":\"\(sub)\",\"aud\":[\"web\",\"mobile\"]}") + ".sig"
}

func testQRTokenCookieChain() {
    let steamID = "76561198000000000"

    // --- the owner's failure, reproduced: finalizelogin answers 200 with
    // transfer_info but no cookie lands; the access-token chain must win. ---
    let accessToken = syntheticJWT(sub: steamID)
    let rig = LoginTestRig()
    rig.jar = [:]
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001"}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"refresh-qr-1","access_token":"\#(accessToken)","account_name":"qr-user"}}"#)
        }
        if url.contains("jwt/finalizelogin") {
            // The owner's live shape: structurally fine, no cookie in the jar.
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[{"url":"https://steamcommunity.com/transfer","params":{"openid":"op-1"}}]}"#)
        }
        if url.contains("/transfer") { return LoginReply(status: 200, body: "{}") }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return LoginReply(status: 404, body: "")
    }
    do {
        let outcome = try runQRLoginFlow(deps: rig.deps())
        let want = jsEncodeURIComponent("\(steamID)||\(accessToken)")
        check("qr tail: finalizelogin yielded no cookie, so the access-token chain wins",
              outcome.cookie == want ? [] : ["got \(outcome.cookie.prefix(30))... want \(want.prefix(30))..."])
        check("qr tail: the cookie is the steamid||accessToken form, percent-encoded",
              outcome.cookie.hasPrefix(steamID) && outcome.cookie.contains("%7C%7C") ? [] : ["got shape: \(outcome.cookie.prefix(30))..."])
        check("qr tail: the account name still surfaces", outcome.username == "qr-user" ? [] : ["got \(outcome.username)"])
    } catch {
        check("qr tail: finalizelogin yielded no cookie, so the access-token chain wins", ["unexpected error: \(error)"])
    }
    check("qr tail: the debug lines record the finalizelogin failure and the chain switch",
          rig.debugLines.contains { $0.contains("finalizelogin did not yield a cookie") } && rig.debugLines.contains { $0.contains("access-token chain") }
              ? [] : ["debug: \(rig.debugLines)"])
    check("qr tail: no token value ever reaches the debug lines",
          !rig.debugLines.joined(separator: " ").contains(accessToken) && !rig.debugLines.joined(separator: " ").contains("refresh-qr-1")
              ? [] : ["a token leaked into the debug lines"])

    // --- no access token in the poll: GenerateAccessTokenForApp supplies one. ---
    let at2 = syntheticJWT(sub: steamID)
    let refresh2 = syntheticJWT(sub: steamID) // the generator needs its sub claim
    let rig2 = LoginTestRig()
    rig2.jar = [:]
    rig2.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001"}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"\#(refresh2)"}}"#)
        }
        if url.contains("GenerateAccessTokenForApp") {
            return LoginReply(status: 200, body: #"{"response":{"access_token":"\#(at2)"}}"#)
        }
        if url.contains("jwt/finalizelogin") {
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[]}"#)
        }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return LoginReply(status: 404, body: "")
    }
    do {
        let outcome = try runQRLoginFlow(deps: rig2.deps())
        let want = jsEncodeURIComponent("\(steamID)||\(at2)")
        check("qr tail: a missing poll access token is fetched via GenerateAccessTokenForApp",
              outcome.cookie == want ? [] : ["got \(outcome.cookie.prefix(30))..."])
    } catch {
        check("qr tail: a missing poll access token is fetched via GenerateAccessTokenForApp", ["unexpected error: \(error)"])
    }
    if let genIdx = rig2.callIndex("GenerateAccessTokenForApp") {
        check("qr tail: the generator call carries the refresh token and its steamid",
              rig2.forms[genIdx]["refresh_token"] == refresh2 && rig2.forms[genIdx]["steamid"] == steamID
                  ? [] : ["got \(rig2.forms[genIdx].keys.sorted())"])
    } else {
        check("qr tail: the generator call carries the refresh token and its steamid", ["GenerateAccessTokenForApp was never called"])
    }

    // --- no access token anywhere: a clear error, not a silent failure. ---
    let rig3 = LoginTestRig()
    rig3.jar = [:]
    let refresh3 = syntheticJWT(sub: steamID)
    rig3.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001"}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"\#(refresh3)"}}"#)
        }
        if url.contains("GenerateAccessTokenForApp") { return LoginReply(status: 404, body: "") }
        if url.contains("jwt/finalizelogin") {
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[]}"#)
        }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return LoginReply(status: 404, body: "")
    }
    var err3 = ""
    do { _ = try runQRLoginFlow(deps: rig3.deps()); err3 = "UNEXPECTED SUCCESS" } catch let e as RuntimeFault { err3 = e.message } catch { err3 = "\(error)" }
    check("qr tail: no access token anywhere is a clear error",
          err3.contains("access-token chain") && err3.contains(LOGIN_DRIFT) ? [] : ["got: \(err3)"])
}

func testJWTSubAndCookieEncoding() {
    let jwt = syntheticJWT(sub: "76561198000000123")
    check("jwt sub: the steamid is decoded from the base64url payload",
          jwtSub(jwt) == "76561198000000123" ? [] : ["got \(jwtSub(jwt) ?? "nil")"])
    check("jwt sub: garbage yields nil", jwtSub("not.a.jwt") == nil ? [] : ["got \(jwtSub("not.a.jwt") ?? "nil")"])
    check("jwt sub: a two-part token yields nil", jwtSub("a.b") == nil ? [] : ["not nil"])
    check("encoding: pipes become %7C and JS-safe characters stay literal",
          jsEncodeURIComponent("123||abc.def-1_2~3") == "123%7C%7Cabc.def-1_2~3" ? [] : ["got \(jsEncodeURIComponent("123||abc.def-1_2~3"))"])
}

// MARK: - QR rotation UX tests

func testQRRotationUX() {
    let rig = LoginTestRig()
    rig.jar = [:]
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaQR") {
            // The interval arrives as a string here on purpose: the flow must
            // honour it either way.
            return LoginReply(status: 200, body: #"{"response":{"client_id":"9001","request_id":"rid-qr","challenge_url":"https://s.team/q/1/9001","interval":"0.6"}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            switch rig.pollsSinceStart {
            case 1: return LoginReply(status: 200, body: #"{"response":{"new_client_id":"9002","new_challenge_url":"https://s.team/q/1/9002"}}"#)
            case 2: return LoginReply(status: 200, body: #"{"response":{"new_client_id":"9003","new_challenge_url":"https://s.team/q/1/9003"}}"#)
            default: return LoginReply(status: 200, body: #"{"response":{"refresh_token":"refresh-qr-1","account_name":"qr-user"}}"#)
            }
        }
        if url.contains("jwt/finalizelogin") {
            rig.jar["steamLoginSecure"] = TEST_COOKIE
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[]}"#)
        }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return LoginReply(status: 404, body: "")
    }
    do {
        let outcome = try runQRLoginFlow(deps: rig.deps())
        check("rotation: the flow completes after two rotations", outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("rotation: the flow completes after two rotations", ["unexpected error: \(error)"])
    }
    check("rotation: all three challenge URLs were rendered",
          rig.qrShown == ["https://s.team/q/1/9001", "https://s.team/q/1/9002", "https://s.team/q/1/9003"] ? [] : ["got \(rig.qrShown)"])
    check("rotation: the full rotation instruction appears exactly once",
          rig.said.filter { $0.contains("Steam rotated the challenge") }.count == 1 ? [] : ["said: \(rig.said)"])
    check("rotation: the second rotation is one short counter line",
          rig.said.contains("(challenge rotated again, x2; scan the latest code)") ? [] : ["said: \(rig.said)"])
    check("rotation: the initial instruction says to scan the LATEST code",
          rig.said.joined(separator: " ").contains("scan THIS code") ? [] : ["said: \(rig.said)"])
    // The two sleeps between the three polls honour the response interval.
    check("rotation: polling honours the response interval (string numbers too)",
          rig.sleepCalls == [0.6, 0.6] ? [] : ["slept \(rig.sleepCalls)"])
}

// MARK: - password tail end-to-end (the owner's password-tab scenario)

func testPasswordTailEndToEnd() {
    // No sessionid cookie anywhere, the full credentials flow: the cookie
    // must come back through the self-generated sessionid finalize tail. The
    // owner should never see the old "no sessionid cookie" error again.
    let rig = LoginTestRig()
    rig.jar = [:]
    do {
        let outcome = try loginOutcome(rig)
        check("password tail: the owner's scenario completes end to end with an empty jar",
              outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("password tail: the owner's scenario completes end to end with an empty jar", ["unexpected error: \(error)"])
    }
    let finForm = rig.forms.first(where: { $0["nonce"] != nil })
    check("password tail: finalize carries the self-generated sessionid",
          finForm?["sessionid"]?.count == 24 && finForm?["sessionid"]?.allSatisfy { "0123456789abcdef".contains($0) } == true
              ? [] : ["got \(finForm?["sessionid"] ?? "nil")"])
    check("password tail: the old 'no sessionid cookie' error cannot surface",
          !rig.said.joined(separator: " ").contains("no sessionid") ? [] : ["the old error surfaced"])
    check("password tail: the debug lines show the finalize shape and the jar names",
          rig.debugLines.contains { $0.contains("finalize: POST") } && rig.debugLines.contains { $0.contains("cookie jar names") }
              ? [] : ["debug: \(rig.debugLines)"])
}

// MARK: - password + approve-in-app tail tests (the owner's live failure)
//
// The owner's password login with his DeviceConfirmation (approve-in-app)
// guard failed live with "the login completed but no steamLoginSecure cookie
// came back": confirmation-confirmed sessions do not finalize, however they
// were started. The credentials flow now runs the same tail as QR:
// finalizelogin first, then the access-token cookie chain.

func testPasswordConfirmationTail() {
    let steamID = "76561198000000000"

    // --- the owner's exact scenario: password + DeviceConfirmation guard,
    // poll brings a mobile-audience token, finalizelogin answers 200 with
    // transfer_info but no cookie lands: the access-token chain must win. ---
    let accessToken = syntheticJWT(sub: steamID)
    let rig = LoginTestRig()
    rig.jar = [:]
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"\#(steamID)","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":4}]}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"refresh-pw-1","access_token":"\#(accessToken)","account_name":"pw-user"}}"#)
        }
        if url.contains("jwt/finalizelogin") {
            // The owner's live shape: structurally fine, no cookie in the jar.
            return LoginReply(status: 200, body: #"{"steamID":"\#(steamID)","transfer_info":[{"url":"https://steamcommunity.com/transfer","params":{"openid":"op-1"}}]}"#)
        }
        if url.contains("/transfer") { return LoginReply(status: 200, body: "{}") }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig)
        let want = jsEncodeURIComponent("\(steamID)||\(accessToken)")
        check("password+confirmation tail: finalizelogin yielded no cookie, so the access-token chain wins",
              outcome.cookie == want ? [] : ["got \(outcome.cookie.prefix(30))... want \(want.prefix(30))..."])
    } catch {
        check("password+confirmation tail: finalizelogin yielded no cookie, so the access-token chain wins", ["unexpected error: \(error)"])
    }
    check("password+confirmation tail: the guard was the approval, no code was prompted",
          rig.guardCodesPrompted == 0 && rig.callIndex("UpdateAuthSessionWithSteamGuardCode") == nil ? [] : ["prompted \(rig.guardCodesPrompted) times"])
    check("password+confirmation tail: the fallback is announced to the owner",
          rig.said.joined(separator: " ").contains("access-token cookie chain") ? [] : ["said: \(rig.said)"])
    check("password+confirmation tail: the fallback warns the store listing rejects the shape",
          rig.said.joined(separator: " ").contains("store listing rejects this cookie shape") ? [] : ["said: \(rig.said)"])
    check("password+confirmation tail: no token value reaches the debug lines",
          !rig.debugLines.joined(separator: " ").contains(accessToken) && !rig.debugLines.joined(separator: " ").contains("refresh-pw-1")
              ? [] : ["a token leaked into the debug lines"])

    // --- variant: the poll omits the access token; the generator supplies
    // one (the refresh token must be a JWT for its sub claim). ---
    let refresh2 = syntheticJWT(sub: steamID)
    let at2 = syntheticJWT(sub: steamID)
    let rig2 = LoginTestRig()
    rig2.jar = [:]
    rig2.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"response":{"client_id":"cid-1","steamid":"\#(steamID)","request_id":"rid-1","allowed_confirmations":[{"confirmation_type":4}]}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"\#(refresh2)"}}"#)
        }
        if url.contains("GenerateAccessTokenForApp") {
            return LoginReply(status: 200, body: #"{"response":{"access_token":"\#(at2)"}}"#)
        }
        if url.contains("jwt/finalizelogin") {
            return LoginReply(status: 200, body: #"{"steamID":"\#(steamID)","transfer_info":[]}"#)
        }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return try defaultLoginHandler(rig2)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig2)
        let want = jsEncodeURIComponent("\(steamID)||\(at2)")
        check("password+confirmation tail: a missing poll access token is fetched via GenerateAccessTokenForApp",
              outcome.cookie == want ? [] : ["got \(outcome.cookie.prefix(30))..."])
    } catch {
        check("password+confirmation tail: a missing poll access token is fetched via GenerateAccessTokenForApp", ["unexpected error: \(error)"])
    }

    // --- the normal case is untouched: when finalizelogin DOES yield the
    // cookie, the fallback never runs (the default handler sets it). ---
    let rig3 = LoginTestRig()
    do {
        let outcome = try loginOutcome(rig3)
        check("password tail: a finalizing session still takes the finalizelogin cookie",
              outcome.cookie == TEST_COOKIE ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("password tail: a finalizing session still takes the finalizelogin cookie", ["unexpected error: \(error)"])
    }
    check("password tail: the fallback was not announced for a finalizing session",
          !rig3.said.joined(separator: " ").contains("access-token cookie chain") ? [] : ["said: \(rig3.said)"])
}

// MARK: - transfer capture tests (the owner's settoken regression question)
//
// The owner's live run: finalizelogin answered 200 with three settoken
// transfers, the jar stayed empty, and the transfers were not logged, so the
// capture could not show whether they ran. The loop was never dropped (it
// lives in finalizeSteamLogin and the shared tail calls it), but now the
// transfers are logged and the capture path is pinned offline: the settoken
// POSTs must run, and the cookie they set must be the one captured.

func testTransferCookieCapture() {
    let rig = LoginTestRig()
    rig.jar = [:]
    rig.handler = { method, url, form in
        if url.contains("BeginAuthSessionViaCredentials") {
            return LoginReply(status: 200, body: #"{"success":true,"requires_twofactor":false,"response":{"client_id":"cid-1","steamid":"76561198000000000","request_id":"rid-1"}}"#)
        }
        if url.contains("PollAuthSessionStatus") {
            return LoginReply(status: 200, body: #"{"response":{"refresh_token":"refresh-token-1"}}"#)
        }
        if url.contains("jwt/finalizelogin") {
            // Structurally fine, but finalizelogin itself sets no cookie.
            return LoginReply(status: 200, body: #"{"steamID":"76561198000000000","transfer_info":[{"url":"https://store.steampowered.com/login/settoken","params":{"nonce":"transfernonce1","auth":"transferauth1"}},{"url":"https://steamcommunity.com/login/settoken","params":{"nonce":"transfernonce2","auth":"transferauth2"}}]}"#)
        }
        if url.contains("settoken") {
            // The settoken POST is what sets the web cookie, like the real one.
            rig.jar["steamLoginSecure"] = "76561198000000000::STORECOOKIE"
            return LoginReply(status: 200, body: "{}")
        }
        if url.contains("steamcommunity.com") { return LoginReply(status: 200, body: "<html>seed</html>") }
        return try defaultLoginHandler(rig)(method, url, form)
    }
    do {
        let outcome = try loginOutcome(rig)
        check("transfer capture: the cookie lands via the settoken POST, no fallback needed",
              outcome.cookie == "76561198000000000::STORECOOKIE" ? [] : ["got \(outcome.cookie)"])
    } catch {
        check("transfer capture: the cookie lands via the settoken POST, no fallback needed", ["unexpected error: \(error)"])
    }
    let settokenForms = rig.forms.filter { $0.keys.contains("auth") }
    check("transfer capture: every settoken POST ran with params + steamID (the scsd hotfix)",
          settokenForms.count == 2 && settokenForms.allSatisfy { $0["nonce"] != nil && $0["auth"] != nil && $0["steamID"] == "76561198000000000" }
              ? [] : ["got \(settokenForms)"])
    check("transfer capture: no fallback was announced",
          !rig.said.joined(separator: " ").contains("access-token cookie chain") ? [] : ["said: \(rig.said)"])
    check("transfer capture: the transfers are logged (URLs + statuses, never the params)",
          rig.debugLines.contains { $0.contains("transfer POST https://store.steampowered.com/login/settoken -> HTTP 200") }
              && rig.debugLines.contains { $0.contains("transfer POST https://steamcommunity.com/login/settoken -> HTTP 200") }
              && !rig.debugLines.joined(separator: " ").contains("transfernonce") && !rig.debugLines.joined(separator: " ").contains("transferauth")
              ? [] : ["debug: \(rig.debugLines)"])
    if let beginIdx = rig.callIndex("BeginAuthSessionViaCredentials") {
        check("platform_type: the credentials begin request declares WebBrowser (2)",
              rig.forms[beginIdx]["platform_type"] == "2" ? [] : ["got \(rig.forms[beginIdx].keys.sorted())"])
    } else {
        check("platform_type: the credentials begin request declares WebBrowser (2)", ["begin was never called"])
    }
}

// MARK: - QR rendering tests (offline: Core Image renders locally)

func testQRRenders() {
    let text = "https://s.team/q/1/1234567890"
    guard let mod = qrModuleMatrix(text) else {
        check("qr render: the module matrix comes back", ["nil"])
        return
    }
    check("qr render: the matrix is square", mod.count == mod[0].count ? [] : ["got \(mod.count) x \(mod[0].count)"])
    // Trim any baked-in quiet zone, then check the finder-pattern corners: a
    // QR code has them at top-left, top-right and bottom-left and nowhere
    // else, which doubles as the orientation check.
    func trimmed(_ m: [[Bool]]) -> [[Bool]] {
        guard let minR = m.indices.first(where: { m[$0].contains(true) }),
              let maxR = m.indices.last(where: { m[$0].contains(true) }) else { return m }
        var minC = Int.max, maxC = 0
        for r in minR...maxR {
            for (c, v) in m[r].enumerated() where v { minC = min(minC, c); maxC = max(maxC, c) }
        }
        return Array(m[minR...maxR].map { Array($0[minC...maxC]) })
    }
    let t = trimmed(mod)
    func finderOK(_ r0: Int, _ c0: Int) -> Bool {
        guard r0 >= 0, c0 >= 0, r0 + 7 <= t.count, c0 + 7 <= t[0].count else { return false }
        for i in 0..<7 {
            for j in 0..<7 {
                let ring = (i == 0 || i == 6 || j == 0 || j == 6)
                let center = (i >= 2 && i <= 4 && j >= 2 && j <= 4)
                if t[r0 + i][c0 + j] != (ring || center) { return false }
            }
        }
        return true
    }
    check("qr render: the finder patterns are where the QR spec says (orientation)",
          finderOK(0, 0) && finderOK(0, t[0].count - 7) && finderOK(t.count - 7, 0) && !finderOK(t.count - 7, t[0].count - 7)
              ? [] : ["corner check failed"])
    check("qr render: the trimmed matrix is a valid QR size (21 + 4k modules)",
          t.count >= 21 && (t.count - 21) % 4 == 0 ? [] : ["got \(t.count)"])

    // ASCII rendering: deterministic, blank quiet zone, block characters.
    guard let ascii = qrASCIIRender(text), let ascii2 = qrASCIIRender(text) else {
        check("qr render: the ASCII QR comes back", ["nil"])
        return
    }
    check("qr render: the ASCII QR is deterministic", ascii == ascii2 ? [] : ["differs between calls"])
    let lines = Array(ascii.split(separator: "\n", omittingEmptySubsequences: false).dropLast()) // the trailing "" after the last \n
    check("qr render: the ASCII quiet zone is blank on all four borders",
          !lines.isEmpty && lines.first!.allSatisfy { $0 == " " } && lines.last!.allSatisfy { $0 == " " }
              && lines.allSatisfy { line in line.prefix(4).allSatisfy { $0 == " " } && line.suffix(4).allSatisfy { $0 == " " } }
              ? [] : ["a border is not blank"])
    check("qr render: the ASCII uses block characters", ascii.contains("█") ? [] : ["no blocks"])

    // The CGImage (the app card's QR): square and module-scaled.
    guard let img = qrCGImage(text, scale: 4) else {
        check("qr render: the CGImage comes back", ["nil"])
        return
    }
    check("qr render: the CGImage is square and module-scaled",
          img.width == img.height && img.width % 4 == 0 && img.width > 84 ? [] : ["got \(img.width) x \(img.height)"])
}

// MARK: - username prefill tests (offline: synthetic and fake-home loginusers.vdf)

func testUsernamePrefill(_ scratch: String) {
    // Two users, the second flagged MostRecent.
    let twoUsers = """
    "users"
    {
        "76561198000000001"
        {
            "AccountName"       "older-account"
            "PersonaName"       "Older"
            "MostRecent"        "0"
            "timestamp"         "100"
        }
        "76561198000000002"
        {
            "AccountName"       "newer-account"
            "PersonaName"       "Newer"
            "MostRecent"        "1"
            "timestamp"         "200"
        }
    }
    """
    check("prefill: the MostRecent user wins",
          steamAccountFromLoginUsers(twoUsers) == "newer-account" ? [] : ["got \(steamAccountFromLoginUsers(twoUsers) ?? "nil")"])

    // The shape on the owner's machine: one user, no MostRecent key at all.
    let singleUser = """
    "users"
    {
        "76561198052202675"
        {
            "AccountName"       "solo-account"
            "PersonaName"       "Solo"
            "RememberPassword"  "1"
            "AutoLogin"         "1"
            "timestamp"         "1796994195"
        }
    }
    """
    check("prefill: a single user with no MostRecent key is that user",
          steamAccountFromLoginUsers(singleUser) == "solo-account" ? [] : ["got \(steamAccountFromLoginUsers(singleUser) ?? "nil")"])

    // No MostRecent anywhere: the largest timestamp is the most recent guess.
    let noFlag = """
    "users"
    {
        "76561198000000001"
        {
            "AccountName"   "stale-account"
            "timestamp"     "100"
        }
        "76561198000000002"
        {
            "AccountName"   "fresh-account"
            "timestamp"     "300"
        }
    }
    """
    check("prefill: without a MostRecent flag the largest timestamp wins",
          steamAccountFromLoginUsers(noFlag) == "fresh-account" ? [] : ["got \(steamAccountFromLoginUsers(noFlag) ?? "nil")"])

    check("prefill: garbage yields no account",
          steamAccountFromLoginUsers("not a vdf at all") == nil ? [] : ["got \(steamAccountFromLoginUsers("not a vdf at all") ?? "nil")"])
    check("prefill: empty text yields no account",
          steamAccountFromLoginUsers("") == nil ? [] : ["got \(steamAccountFromLoginUsers("") ?? "nil")"])

    // Missing file is graceful: no Steam install means an empty prefill, never a failure.
    let emptyHome = scratch + "/prefill-empty-home"
    try? fm.createDirectory(atPath: emptyHome, withIntermediateDirectories: true)
    check("prefill: a missing loginusers.vdf is graceful",
          loginusersMostRecentAccount(homeDir: emptyHome) == nil ? [] : ["got \(loginusersMostRecentAccount(homeDir: emptyHome) ?? "nil")"])

    // Found through the standard Steam config location under a fake HOME.
    let fakeHome = scratch + "/prefill-fake-home"
    let configDir = fakeHome + "/Library/Application Support/Steam/config"
    do {
        try fm.createDirectory(atPath: configDir, withIntermediateDirectories: true)
        try singleUser.write(toFile: configDir + "/loginusers.vdf", atomically: true, encoding: .utf8)
        check("prefill: loginusers.vdf is read from the Steam config location",
              loginusersMostRecentAccount(homeDir: fakeHome) == "solo-account" ? [] : ["got \(loginusersMostRecentAccount(homeDir: fakeHome) ?? "nil")"])
    } catch {
        check("prefill: loginusers.vdf is read from the Steam config location", ["unexpected error: \(error)"])
    }

    // The prompt/resolve logic both surfaces share.
    check("prefill: Enter on an empty line keeps the prefill",
          resolveUsernameInput("   ", prefill: "someone") == "someone" ? [] : ["got \(resolveUsernameInput("   ", prefill: "someone"))"])
    check("prefill: a typed username overrides the prefill",
          resolveUsernameInput("typed", prefill: "someone") == "typed" ? [] : ["got \(resolveUsernameInput("typed", prefill: "someone"))"])
    check("prefill: no prefill and empty input stays empty (the usage fault fires downstream)",
          resolveUsernameInput("", prefill: nil) == "" ? [] : ["got \(resolveUsernameInput("", prefill: nil))"])

    var lastPrompt = ""
    do {
        let accepted = try promptSteamUsername(prefill: "someone", read: { p in lastPrompt = p; return "" })
        check("prefill: the CLI prompt shows the default and Enter accepts it",
              accepted == "someone" && lastPrompt == "Steam username [someone]" ? [] : ["got \(accepted), prompt was \"\(lastPrompt)\""])
        let overridden = try promptSteamUsername(prefill: "someone", read: { _ in "other" })
        check("prefill: a typed username overrides at the prompt", overridden == "other" ? [] : ["got \(overridden)"])
        let plain = try promptSteamUsername(prefill: nil, read: { p in lastPrompt = p; return "x" })
        check("prefill: no detected account means a plain prompt",
              plain == "x" && lastPrompt == "Steam username" ? [] : ["got \(plain), prompt was \"\(lastPrompt)\""])
    } catch {
        check("prefill: the prompt logic runs", ["unexpected error: \(error)"])
    }
    do {
        _ = try promptSteamUsername(prefill: "someone", read: { _ in nil })
        check("prefill: EOF at the username prompt is a usage fault", ["no fault thrown"])
    } catch is UsageFault {
        check("prefill: EOF at the username prompt is a usage fault", [])
    } catch {
        check("prefill: EOF at the username prompt is a usage fault", ["wrong fault: \(error)"])
    }
}

// MARK: - entry point (called from cloudfetch.swift's CLOUDFETCH_TEST branch)

func runCloudFetchTestHarness(_ argv: [String]) {
    let repo = argv.count > 1 ? argv[1] : tfm.currentDirectoryPath
    let scratch = repo + "/build/scratch/cloudfetch-test"
    guard scratch.hasSuffix("/build/scratch/cloudfetch-test") else {
        print("FAIL: refusing to wipe unexpected scratch path \(scratch)")
        exit(1)
    }
    try? tfm.removeItem(atPath: scratch)
    do {
        try tfm.createDirectory(atPath: scratch, withIntermediateDirectories: true)
    } catch {
        print("FAIL: cannot create \(scratch): \(error)")
        exit(1)
    }

    testSyntheticSinglePage()
    testMultiPageFollowing()
    testDateRules()
    testSizeRules()
    testLocalPaths()
    testVDFParsing(scratch)
    testSessionVerbs()
    testUsageErrors(scratch)
    testRSAHelpers()
    testLoginHappyPathNoGuard()
    testLoginGuardPath()
    testLoginGuardRejected()
    testLoginBadCredentials()
    testLoginCaptcha()
    testLoginDrift()
    testLoginPollTimeout()
    testLoginRSARetry()
    testLoginPrompts()
    testLoginPasswordNeverLeaked()
    testLoginUsageErrors()
    testLoginKeychainWiring(scratch)
    testImport(scratch)
    testUsernamePrefill(scratch)
    testAdaptiveGuard()
    testQRLogin()
    testQRRenders()
    testQRTokenCookieChain()
    testJWTSubAndCookieEncoding()
    testQRRotationUX()
    testPasswordTailEndToEnd()
    testPasswordConfirmationTail()
    testTransferCookieCapture()
    testFixtures(repo)

    print("")
    print("cloudfetch_test: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
}