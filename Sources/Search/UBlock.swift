import CryptoKit
import Foundation
import WebKit

// uBlock for WebKit (local branch hark/mv2-support). Off by default:
// Settings key "ublock.on".
//
// uBlock Origin itself can't block requests in a WebKit browser: WebKit has no
// blocking webRequest. This takes uBO's own default filter lists (uBO filters,
// badware, privacy, unbreak, quick fixes, EasyList, EasyPrivacy, Peter Lowe,
// URLhaus) and compiles them, natively, into WKContentRuleLists, which WebKit
// enforces in its networking before a request is made, the same way Shield's
// short list works. Cosmetic filters (##) become css-display-none rules.
// Procedural cosmetic filters and scriptlets (+js) are collected for the page
// engine (UBlockPage.swift), which runs them at document start.
//
// The filter syntax handled here is uBO's (https://github.com/gorhill/uBlock/wiki/Static-filter-syntax).
// The lists are GPLv3 / CC BY-SA as their authors publish them; they are
// downloaded, never bundled. Code that is ported from uBO says so where it is.

/// What one compile of the lists produced.
struct UBlockCompiled {
    /// Network rules, each shard under WebKit's per-list rule limit, every
    /// shard ending with all exception rules (an exception only lifts rules
    /// in its own list).
    var networkShards: [[[String: Any]]] = []
    /// Cosmetic rules: css-display-none, generic and per site.
    var cosmetic: [[String: Any]] = []
    /// For the page engine: host ("" for every site) to entries.
    var procedural: [String: [String]] = [:]
    var scriptlets: [String: [String]] = [:]
    /// Hosts where a +js() exception (#@#+js()) turns all scriptlets off.
    var scriptletOff: Set<String> = []
    var stats: [String: Int] = [:]
}

enum UBlockFilters {
    static let lists: [(name: String, url: String)] = [
        ("ublock-filters", "https://ublockorigin.github.io/uAssets/filters/filters.min.txt"),
        ("ublock-badware", "https://ublockorigin.github.io/uAssets/filters/badware.min.txt"),
        ("ublock-privacy", "https://ublockorigin.github.io/uAssets/filters/privacy.min.txt"),
        ("ublock-unbreak", "https://ublockorigin.github.io/uAssets/filters/unbreak.min.txt"),
        ("ublock-quick-fixes", "https://ublockorigin.github.io/uAssets/filters/quick-fixes.min.txt"),
        ("easylist", "https://ublockorigin.github.io/uAssets/thirdparties/easylist.txt"),
        ("easyprivacy", "https://ublockorigin.github.io/uAssets/thirdparties/easyprivacy.txt"),
        ("plowe", "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=hosts&showintro=1&mimetype=plaintext"),
        ("urlhaus", "https://malware-filter.gitlab.io/urlhaus-filter/urlhaus-filter-online.txt"),
    ]

    /// Rules per network list. WebKit's ceiling is 150,000; smaller shards
    /// compile faster and in parallel.
    static let shardSize = 60_000
    /// Selectors per generic hiding rule.
    static let selectorsPerRule = 250

    static let procedural = [
        ":has-text(", ":upward(", ":xpath(", ":matches-css(", ":matches-css-before(", ":matches-css-after(",
        ":min-text-length(", ":remove(", ":style(", ":others(", ":watch-attr(", ":matches-path(",
        ":matches-attr(", ":matches-prop(", ":if(", ":if-not(", ":remove-attr(", ":remove-class(",
        ":matches-media(", ":shadow(", ":spath(", ":-abp-has(", ":-abp-contains(", ":contains(",
    ]

    // MARK: compile

    static func compile(_ texts: [String]) -> UBlockCompiled {
        var out = UBlockCompiled()
        var blocks: [[String: Any]] = []
        var exceptions: [[String: Any]] = []
        var generic: [String] = []
        var genericExcept: [String: Set<String>] = [:]   // selector -> hosts
        var specific: [String: Set<String>] = [:]         // selector -> hosts
        var specificNot: [String: Set<String>] = [:]      // ~host##sel -> generic except hosts
        var noGeneric: Set<String> = []                   // $generichide / $elemhide hosts
        var bad: Set<String> = []
        var stats: [String: Int] = [:]
        func count(_ k: String) { stats[k, default: 0] += 1 }

        // $badfilter first: it cancels filters in any list.
        for text in texts {
            text.enumerateLines { line, _ in
                if line.hasSuffix("$badfilter") || line.contains(",badfilter") {
                    bad.insert(line.replacingOccurrences(of: ",badfilter", with: "").replacingOccurrences(of: "$badfilter", with: ""))
                }
            }
        }

        for text in texts {
            text.enumerateLines { raw, _ in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty, !line.hasPrefix("!"), !line.hasPrefix("[") else { return }
                if line.hasPrefix("#"), !line.hasPrefix("##"), !line.hasPrefix("#@#"), !line.hasPrefix("#?#") { return }
                guard !bad.contains(line) else { count("badfiltered"); return }

                // Hosts file lines (Peter Lowe).
                if line.hasPrefix("127.0.0.1 ") || line.hasPrefix("0.0.0.0 ") {
                    let host = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    guard isHost(host), host != "localhost", host != "0.0.0.0" else { return }
                    blocks.append(["trigger": ["url-filter": hostAnchor + escape(host) + "[/:]"], "action": ["type": "block"]])
                    count("network")
                    return
                }

                // Cosmetic and scriptlets.
                if let (domains, sep, body) = splitCosmetic(line) {
                    let (incl, excl) = parseDomains(domains, separator: ",")
                    switch sep {
                    case "##", "#?#":
                        if body.hasPrefix("+js(") {
                            let hosts = incl.isEmpty ? [""] : incl
                            for h in hosts { out.scriptlets[h, default: []].append(body) }
                            count("scriptlet")
                        } else if body.hasPrefix("^") {
                            count("unsupported-html-filter")
                        } else if isProcedural(body) || sep == "#?#" {
                            let hosts = incl.isEmpty ? [""] : incl
                            for h in hosts { out.procedural[h, default: []].append(body) }
                            count("procedural")
                        } else if !cssOK(body) {
                            count("unsupported-css")
                        } else if incl.isEmpty && excl.isEmpty {
                            generic.append(body); count("cosmetic-generic")
                        } else if incl.isEmpty {
                            specificNot[body, default: []].formUnion(excl); count("cosmetic-generic")
                        } else {
                            specific[body, default: []].formUnion(incl); count("cosmetic-specific")
                        }
                    case "#@#", "#@?#":
                        if body.hasPrefix("+js(") {
                            if body == "+js()" { out.scriptletOff.formUnion(incl) }
                            count("scriptlet-exception")
                        } else {
                            genericExcept[body, default: []].formUnion(incl)
                            if var hosts = specific[body] { hosts.subtract(incl); specific[body] = hosts }
                            count("cosmetic-exception")
                        }
                    default:
                        count("unsupported-cosmetic")  // #$#, #%#: AdGuard syntax
                    }
                    return
                }

                // Network.
                guard let rule = network(line, noGeneric: &noGeneric) else { count("network-unsupported"); return }
                if (rule["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" {
                    exceptions.append(rule); count("network-exception")
                } else {
                    blocks.append(rule); count("network")
                }
            }
        }

        // Network shards, exceptions in each.
        let room = max(1000, shardSize - exceptions.count)
        var i = 0
        repeat {
            let chunk = Array(blocks[i..<min(i + room, blocks.count)])
            out.networkShards.append(chunk + exceptions)
            i += room
        } while i < blocks.count

        // Generic cosmetic, in batches, off where $generichide or #@# says.
        let excepted = Set(genericExcept.keys)
        let plain = generic.filter { !excepted.contains($0) }
        let unless = noGeneric.sorted().map { "*" + $0 }
        for start in stride(from: 0, to: plain.count, by: selectorsPerRule) {
            let selectors = plain[start..<min(start + selectorsPerRule, plain.count)].joined(separator: ", ")
            var trigger: [String: Any] = ["url-filter": ".*"]
            if !unless.isEmpty { trigger["unless-domain"] = unless }
            out.cosmetic.append(["trigger": trigger, "action": ["type": "css-display-none", "selector": selectors]])
        }
        for selector in generic where excepted.contains(selector) {
            let off = (genericExcept[selector] ?? []).union(noGeneric).sorted().map { "*" + $0 }
            var trigger: [String: Any] = ["url-filter": ".*"]
            if !off.isEmpty { trigger["unless-domain"] = off }
            out.cosmetic.append(["trigger": trigger, "action": ["type": "css-display-none", "selector": selector]])
        }
        for (selector, hosts) in specificNot {
            let off = hosts.union(genericExcept[selector] ?? []).sorted().map { "*" + $0 }
            out.cosmetic.append(["trigger": ["url-filter": ".*", "unless-domain": off], "action": ["type": "css-display-none", "selector": selector]])
        }
        // Site-specific, grouped by site set so one rule carries many selectors.
        var bySites: [String: [String]] = [:]
        for (selector, hosts) in specific where !hosts.isEmpty {
            bySites[hosts.sorted().joined(separator: ","), default: []].append(selector)
        }
        for (key, selectors) in bySites {
            let hosts = key.split(separator: ",").map { "*" + $0 }
            for start in stride(from: 0, to: selectors.count, by: selectorsPerRule) {
                out.cosmetic.append(["trigger": ["url-filter": ".*", "if-domain": hosts],
                                     "action": ["type": "css-display-none", "selector": selectors[start..<min(start + selectorsPerRule, selectors.count)].joined(separator: ", ")]])
            }
        }
        out.stats = stats
        return out
    }

    // MARK: network filters

    static let hostAnchor = "^[^:]+://+([^:/]+\\.)?"

    /// One network filter as a WebKit rule, or nil for one WebKit can't
    /// express (counted, never approximated more loosely than uBO means).
    static func network(_ line: String, noGeneric: inout Set<String>) -> [String: Any]? {
        var text = line
        let exception = text.hasPrefix("@@")
        if exception { text.removeFirst(2) }
        var options: [String] = []
        if let dollar = optionsStart(text) {
            options = text[text.index(after: dollar)...].split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            text = String(text[..<dollar])
        }
        var trigger: [String: Any] = [:]
        var types: Set<String> = []
        var notTypes: Set<String> = []
        var context: Set<String> = []
        var caseSensitive = false
        var hideOnly = false
        func want(_ t: String, _ negated: Bool) { if negated { notTypes.insert(t) } else { types.insert(t) } }
        for option in options {
            let negated = option.hasPrefix("~")
            let name = negated ? String(option.dropFirst()) : option
            let pair = name.split(separator: "=", maxSplits: 1).map(String.init)
            let key = pair.first ?? "", value: String? = pair.count > 1 ? pair[1] : nil
            switch key {
            case "third-party", "3p": trigger["load-type"] = [negated ? "first-party" : "third-party"]
            case "first-party", "1p": trigger["load-type"] = [negated ? "third-party" : "first-party"]
            case "script": want("script", negated)
            case "image": want("image", negated)
            case "stylesheet", "css": want("style-sheet", negated)
            case "font": want("font", negated)
            case "media": want("media", negated)
            case "xmlhttprequest", "xhr", "websocket", "other", "object", "object-subrequest": want("raw", negated)
            case "ping", "beacon": want("ping", negated)
            case "subdocument", "frame":
                if negated { notTypes.insert("document") } else { types.insert("document"); context.insert("child-frame") }
            case "document", "doc":
                if negated { return nil }
                types.insert("document"); context.insert("top-frame")
            case "popup": if negated { return nil }; types.insert("popup")
            case "all": types.formUnion(["document", "image", "style-sheet", "script", "font", "raw", "media", "popup", "ping"])
            case "domain", "from":
                let (incl, excl) = parseDomains(value ?? "", separator: "|")
                if !incl.isEmpty { trigger["if-domain"] = incl.map { "*" + $0 } }
                else if !excl.isEmpty { trigger["unless-domain"] = excl.map { "*" + $0 } }
                else { return nil }
            case "match-case": caseSensitive = true
            case "important", "redirect", "redirect-rule", "strict1p", "strict3p", "_", "ehide", "elemhide", "generichide", "ghide", "specifichide", "shide":
                if ["generichide", "ghide", "elemhide", "ehide"].contains(key), exception { hideOnly = true }
                if key == "redirect-rule" { return nil }
            default:
                // removeparam, csp, header, permissions, replace, urlskip,
                // denyallow, to, method, ipaddress, cname, inline-script…
                return nil
            }
        }
        if hideOnly {
            // @@||site^$generichide: no generic hiding there.
            if let host = hostOnly(text) { noGeneric.insert(host) }
            return nil
        }
        if !notTypes.isEmpty && types.isEmpty {
            types = Set(["document", "image", "style-sheet", "script", "font", "raw", "media", "popup", "ping"]).subtracting(notTypes)
        }
        guard let filter = urlFilter(text) else { return nil }
        trigger["url-filter"] = filter
        if caseSensitive { trigger["url-filter-is-case-sensitive"] = true }
        if !types.isEmpty { trigger["resource-type"] = types.sorted() }
        if !context.isEmpty, context.count == 1 { trigger["load-context"] = Array(context) }
        return ["trigger": trigger, "action": ["type": exception ? "ignore-previous-rules" : "block"]]
    }

    /// uBO's pattern syntax to WebKit's regular expression subset (no
    /// alternation, no counted repeats).
    static func urlFilter(_ pattern: String) -> String? {
        var p = pattern
        guard p.allSatisfy({ $0.isASCII }) else { return nil }
        if p.hasPrefix("/"), p.hasSuffix("/"), p.count > 2 {
            let body = String(p.dropFirst().dropLast())
            for bad in ["|", "{", "\\d", "\\w", "\\s", "\\b", "(?", "\\D", "\\W", "\\S"] where body.contains(bad) { return nil }
            return body
        }
        if p.isEmpty || p == "*" { return nil }  // would match everything: uBO needs options for those
        var out = ""
        if p.hasPrefix("||") { out = hostAnchor; p.removeFirst(2) }
        else if p.hasPrefix("|") { out = "^"; p.removeFirst() }
        var tail = ""
        if p.hasSuffix("|") { tail = "$"; p.removeLast() }
        let chars = Array(p)
        for (i, c) in chars.enumerated() {
            switch c {
            case "*": out += ".*"
            case "^": out += (i == chars.count - 1 && tail.isEmpty) ? "([/:?&=].*)?$" : "[/:?&=]"
            case ".", "+", "?", "$", "{", "}", "(", ")", "[", "]", "\\", "|": out += "\\" + String(c)
            default: out += String(c)
            }
        }
        out += tail
        if out.hasPrefix(".*") { out.removeFirst(2) }
        return out.isEmpty ? nil : out
    }

    // MARK: pieces

    static func optionsStart(_ text: String) -> String.Index? {
        // The last $ that isn't inside a /regex/.
        guard let dollar = text.lastIndex(of: "$") else { return nil }
        if text.hasPrefix("/"), let slash = text.lastIndex(of: "/"), slash > dollar { return nil }
        return dollar
    }

    static func splitCosmetic(_ line: String) -> (String, String, String)? {
        for sep in ["#@?#", "#@$#", "#@%#", "#@#", "#?#", "#$#", "#%#", "##"] {
            if let r = line.range(of: sep) {
                let domains = String(line[..<r.lowerBound])
                // A network filter with a # in its path has a / or | before it.
                if domains.contains("/") || domains.contains("|") || domains.contains("$") { return nil }
                return (domains, sep, String(line[r.upperBound...]))
            }
        }
        return nil
    }

    static func parseDomains(_ text: String, separator: Character) -> ([String], [String]) {
        var incl: [String] = [], excl: [String] = []
        for part in text.split(separator: separator) {
            var d = part.trimmingCharacters(in: .whitespaces).lowercased()
            let not = d.hasPrefix("~")
            if not { d.removeFirst() }
            if d.hasSuffix(".*") { d = String(d.dropLast(2)) + ".com" }  // entity: best effort
            guard isHost(d) else { continue }
            if not { excl.append(d) } else { incl.append(d) }
        }
        return (incl, excl)
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: ".", with: "\\.")
    }

    static func isHost(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") }
    }

    static func hostOnly(_ pattern: String) -> String? {
        var p = pattern
        guard p.hasPrefix("||") else { return nil }
        p.removeFirst(2)
        if p.hasSuffix("^") { p.removeLast() }
        return isHost(p) ? p.lowercased() : nil
    }

    static func isProcedural(_ s: String) -> Bool {
        procedural.contains { s.contains($0) }
    }

    /// Selectors WebKit's content blockers accept: a bad one fails the whole
    /// list's compile, so anything odd is left to the page engine instead.
    static func cssOK(_ s: String) -> Bool {
        guard s.allSatisfy({ $0.isASCII }), !s.contains("{"), !s.contains("}"), !s.hasPrefix("+") else { return false }
        for bad in [":-abp", ":nth-ancestor", ":matches(", "::", ":watch", ":is(", ":where("] where s.contains(bad) { return false }
        return true
    }
}


// MARK: - lists, compiling, and handing them to pages

@MainActor
final class UBlock: ObservableObject {
    static let shared = UBlock()
    static let key = "ublock.on"
    static var on: Bool { Store.settings.bool(forKey: key) }

    @Published private(set) var lists: [WKContentRuleList] = []
    @Published private(set) var status = "off"
    @Published private(set) var stats: [String: Int] = [:]
    private(set) var compiled: UBlockCompiled?
    private var working = false
    private var clock: Timer?

    static var folder: URL {
        Store.folder.appendingPathComponent("uBlock", isDirectory: true)
    }

    /// At launch and from the setting: fetch what is stale (older than four
    /// days, as uBO's default), compile, and give every page the lists.
    func start() {
        guard UBlock.on else { stop(); return }
        if clock == nil {
            clock = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { _ in
                MainActor.assumeIsolated { UBlock.shared.refresh(force: false) }
            }
        }
        refresh(force: false)
    }

    func stop() {
        clock?.invalidate(); clock = nil
        lists = []
        status = "off"
        Shield.shared.reapply()
    }

    func refresh(force: Bool) {
        guard UBlock.on, !working else { return }
        working = true
        status = "updating lists"
        Task.detached(priority: .utility) {
            let texts = await UBlock.fetchAll(force: force)
            let result = UBlockFilters.compile(texts)
            await MainActor.run { UBlock.shared.install(result) }
        }
    }

    nonisolated static func fetchAll(force: Bool) async -> [String] {
        let files = FileManager.default
        let folder = Store.folder.appendingPathComponent("uBlock", isDirectory: true)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        var texts: [String] = []
        for list in UBlockFilters.lists {
            let file = folder.appendingPathComponent(list.name + ".txt")
            let age = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { -$0.timeIntervalSinceNow } ?? .infinity
            if force || age > 4 * 24 * 60 * 60, let url = URL(string: list.url) {
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                if let (data, response) = try? await ProxyNetwork.session.data(for: request),
                   (response as? HTTPURLResponse)?.statusCode == 200, data.count > 100 {
                    try? data.write(to: file, options: .atomic)
                }
            }
            if let text = try? String(contentsOf: file, encoding: .utf8) { texts.append(text) }
        }
        return texts
    }

    private func install(_ result: UBlockCompiled) {
        compiled = result
        stats = result.stats
        UBlockPage.shared.update(result)
        guard let store = WKContentRuleListStore.default() else { working = false; status = "no rule store"; return }
        status = "compiling"
        let groups = result.networkShards + [result.cosmetic]
        var made: [[WKContentRuleList]] = Array(repeating: [], count: groups.count)
        var left = groups.count
        var failures: [String] = []
        for (index, rules) in groups.enumerated() {
            compileSplitting(rules, tag: "\(index)", store: store, dropped: &failures) { lists, bad in
                made[index] = lists
                failures.append(contentsOf: bad)
                left -= 1
                if left == 0 { UBlock.shared.ready(made.flatMap { $0 }, failures: failures, store: store) }
            }
        }
    }

    /// Compile a rule array; when WebKit rejects it, split in halves until the
    /// single rejected rules are isolated and dropped, so one bad rule never
    /// loses a list.
    private func compileSplitting(_ rules: [[String: Any]], tag: String, store: WKContentRuleListStore,
                                  dropped: inout [String], done: @escaping @MainActor ([WKContentRuleList], [String]) -> Void) {
        guard !rules.isEmpty else { done([], []); return }
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { done([], []); return }
        let hash = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        let identifier = "ublock-\(tag)-\(hash)"
        store.lookUpContentRuleList(forIdentifier: identifier) { found, _ in
            MainActor.assumeIsolated {
                if let found { done([found], []); return }
                store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, error in
                    MainActor.assumeIsolated {
                        if let list { done([list], []); return }
                        if rules.count == 1 {
                            let text = (try? JSONSerialization.data(withJSONObject: rules[0]))
                                .flatMap { String(data: $0, encoding: .utf8) } ?? "?"
                            NSLog("uBlock: dropped rejected rule %@", text)
                            done([], ["dropped 1 rule: " + text.prefix(160)])
                            return
                        }
                        let mid = rules.count / 2
                        var parts: [[WKContentRuleList]] = [[], []]
                        var bad: [String] = []
                        var pending = 2
                        var scratch: [String] = []
                        let finish: @MainActor () -> Void = {
                            pending -= 1
                            if pending == 0 { done(parts[0] + parts[1], bad) }
                        }
                        self.compileSplitting(Array(rules[..<mid]), tag: tag + "a", store: store, dropped: &scratch) { l, b in
                            parts[0] = l; bad += b; finish()
                        }
                        self.compileSplitting(Array(rules[mid...]), tag: tag + "b", store: store, dropped: &scratch) { l, b in
                            parts[1] = l; bad += b; finish()
                        }
                    }
                }
            }
        }
    }

    private func ready(_ made: [WKContentRuleList], failures: [String], store: WKContentRuleListStore) {
        working = false
        lists = made
        status = failures.isEmpty ? "on: \(lists.count) lists" : "on, with trouble: " + failures.joined(separator: "; ")
        NSLog("uBlock: %@ %@", status, String(describing: stats))
        Shield.shared.reapply()
        let keep = Set(lists.map(\.identifier))
        store.getAvailableContentRuleListIdentifiers { ids in
            for old in ids ?? [] where old.hasPrefix("ublock-") && !keep.contains(old) {
                store.removeContentRuleList(forIdentifier: old) { _ in }
            }
        }
    }
}
