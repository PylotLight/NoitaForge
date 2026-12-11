import Foundation

// cloudfetch_test.swift — offline harness for tools/cloudfetch.swift.
// Drives the real parsers, the date/size rules, the remotecache.vdf scanner,
// the Keychain session verbs (against a throwaway service via
// NOITAFORGE_CLOUDFETCH_SERVICE, so the owner's stored cookie is never
// touched) and the usage errors, all in-process. No network is used: nothing
// here reaches Steam, and the Keychain service override keeps the test clear
// of the real "noitaforge-cloudfetch" service.
//
// Build (two steps; the tool's source must be compiled as main.swift so the
// harness entry point can live in this file as plain declarations):
//   mkdir -p build/scratch/cfmain && cp tools/cloudfetch.swift build/scratch/cfmain/main.swift
//   xcrun swiftc -DCLOUDFETCH_TEST build/scratch/cfmain/main.swift tools/cloudfetch_test.swift -o build/native/cloudfetch_test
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
    testFixtures(repo)

    print("")
    print("cloudfetch_test: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
}