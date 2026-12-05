import Foundation
import CryptoKit

enum NativeSource {
    static let languages: Object = ["zh-CN": "简体中文", "zh-TW": "繁體中文", "en": "English", "fr": "Français",
        "ja": "日本語", "ko": "한국어", "de": "Deutsch", "es": "Español", "ru": "Русский", "vi": "Tiếng Việt", "pt-BR": "Português (Brasil)", "tr": "Türkçe", "th": "ไทย"]

    static func locale(_ language: String) throws -> Any {
        guard languages[language] != nil else { throw HostError("Unsupported language") }
        if ["zh-CN", "zh-TW", "en"].contains(language) { return null }
        let source = try Resources.string("locales/\(language).mjs")
        guard let start = source.range(of: "export default ") else { throw HostError("Invalid locale pack") }
        let body = source[start.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ";"))
        return try JSONSerialization.jsonObject(with: Data(normalizeJSObjectLiteral(body).utf8))
    }

    /// Normalizes the JS object literal format used in `lib/locales/*.mjs` (unquoted keys and
    /// trailing commas) into strict JSON without altering string literal contents.
    static func normalizeJSObjectLiteral(_ source: String) -> String {
        let bytes = Array(source.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 256)
        var i = 0
        var lastSignificant: UInt8 = 0
        func isSpace(_ b: UInt8) -> Bool { b == 32 || b == 9 || b == 10 || b == 13 }
        func isIdentStart(_ b: UInt8) -> Bool { (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95 || b == 36 }
        func isIdentPart(_ b: UInt8) -> Bool { isIdentStart(b) || (b >= 48 && b <= 57) }
        while i < bytes.count {
            let b = bytes[i]
            if b == 34 { // '"'
                out.append(b); i += 1
                while i < bytes.count {
                    let c = bytes[i]; out.append(c); i += 1
                    if c == 92 && i < bytes.count { out.append(bytes[i]); i += 1 }
                    else if c == 34 { break }
                }
                lastSignificant = 34
                continue
            }
            if b == 44 { // ','
                var j = i + 1
                while j < bytes.count && isSpace(bytes[j]) { j += 1 }
                if j < bytes.count && (bytes[j] == 125 || bytes[j] == 93) { i += 1; continue } // drop trailing comma before '}' or ']'
                out.append(b); lastSignificant = b; i += 1
                continue
            }
            if (lastSignificant == 123 || lastSignificant == 44) && isIdentStart(b) {
                var j = i + 1
                while j < bytes.count && isIdentPart(bytes[j]) { j += 1 }
                var k = j
                while k < bytes.count && isSpace(bytes[k]) { k += 1 }
                if k < bytes.count && bytes[k] == 58 { // ':'
                    out.append(34)
                    out.append(contentsOf: bytes[i..<j])
                    out.append(34)
                    lastSignificant = 34
                    i = j
                    continue
                }
            }
            out.append(b)
            if !isSpace(b) { lastSignificant = b }
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func custom(paths: Paths, language: String) throws -> [[String]] {
        let url = paths.data.appendingPathComponent("custom-i18n.json")
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        guard data.count <= 512 * 1024 else { throw HostError("Custom dictionary exceeds 512 KB") }
        let raw = try JSONSerialization.jsonObject(with: data)
        let root = dict(raw)
        let parsed = root[language] ?? (["zh-CN", "zh-TW"].contains(language) ? raw : [:])
        let entries: [[String]]
        if let pairs = parsed as? [[String]] { entries = pairs }
        else { entries = dict(parsed).sorted(by: { $0.key < $1.key }).compactMap { key, value in (value as? String).map { [key, $0] } } }
        return entries.prefix(2000).compactMap { pair in
            guard pair.count == 2 else { return nil }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines), value = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty, key.count <= 2000, value.count <= 2000 else { return nil }
            return [key, value]
        }
    }

    static func customCSS(paths: Paths) throws -> String {
        let url = paths.data.appendingPathComponent("custom.css")
        guard fileManager.fileExists(atPath: url.path) else { return "" }
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 256 * 1024 else {
            throw HostError("Custom CSS exceeds 256 KB")
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func declarations(_ source: String) throws -> [String] {
        let regex = try NSRegularExpression(pattern: "(?:\\b(?:var|const|let)\\s+|[,;])([A-Za-z_$][\\w$]*)\\s*=")
        let ns = source as NSString
        let names = Set(regex.matches(in: source, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) })
        guard !names.isEmpty else { throw HostError("No native component declarations found") }
        return names.sorted()
    }

    static func build(origin: String, names: [String], paths: Paths, settings: Settings, fxRate: Double, fxRates: Object = [:], isRemote: Bool = false, sshHost: String = "") throws -> String {
        let current = settings.value, language = text(current["language"])
        let aliases = "B,HC,IC,JC,KC,GC,Uy,XP,UP,TP,VP,dq,k0,Sy,kT,lT,mT,nT,um,HU,I,tc,Wb,IJ,LN,VD,Wz,YF,MUa,Gy,Shd,createProjectMsg,convActions"
        let scripts = try ["native-ssh-paste.mjs", "native-sidebar-drop.mjs", "native-composer-drop.mjs", "native-auto-allow.mjs", "native-client.js", "native-i18n.js",
                           "calendar-vendor.js", "native-fonts.js", "native-panels.js", "native-sidebar-monitor.js", "native-ui.js"].map { name in
            try Resources.script(name)
                .replacingOccurrences(of: "const version = '2.19.16';", with: "const version = '\(version)';")
                .replacingOccurrences(of: "const version='2.19.16';", with: "const version='\(version)';")
        }.joined(separator: "\n")
        let calculationSources = try ["dashboard.mjs", "cache.mjs", "account-helpers.mjs", "context.mjs", "progress-core.mjs", "request-events.mjs", "session-core.mjs", "pricing-core.mjs", "subagents.mjs", "session-pricing.mjs", "session-markdown.mjs", "native-bindings.js", "presentation.js"].map(Resources.string).joined(separator: "\n")
        let bundleHash = SHA256.hash(data: Data((version + scripts + calculationSources).utf8)).map { String(format: "%02x", $0) }.joined()
        let css = try customCSS(paths: paths)
        return """
        if(location.origin===\(try json(origin))&&window===window.top&&(globalThis.__agyPowertools?.version!==\(try json(version))||globalThis.__agyPowertools?.bundleHash!==\(try json(bundleHash))||globalThis.__agyPowertools?.status?.healthy===false)&&!globalThis.__agyNativeBootPending){
          globalThis.__agyBundleHash=\(try json(bundleHash));
          globalThis.__agyCustomCss=\(try json(css));
          globalThis.__agyCustomCssRevision=0;
          globalThis.__agyPasteFileMaxBytes=33554432;
          globalThis.__agyDefaultSettings=\(try json(settings.defaults));
          globalThis.__agyInitialSettings=\(try json(current));
          globalThis.__agyHostCapabilities={host:'swift',beta:false,sshSync:true,nativeUpdates:false,lazyDashboard:true,externalSubagents:false,sharedQuotaPool:false,codexQuota:false};
          globalThis.__agyIsRemoteSsh=\(isRemote ? "true" : "false");
          globalThis.__agyRemoteHost=\(try json(sshHost));
          globalThis.__agyFxRate=\(fxRate);
          globalThis.__agyFxRates=\(try json(fxRates));
          globalThis.__agyCurrencyMeta=\(try json(readObject(Resources.url("currencies.json"))));
          globalThis.__agyLanguages=\(try json(languages));
          globalThis.__agyLocalePack=\(try json(locale(language)));
          globalThis.__agyCustomI18n=\(try json(custom(paths: paths, language: language)));
          globalThis.__agyProject={name:'Agy Powertools macOS',githubUrl:'https://github.com/WhiteBr1ck/agy-powertools',subscriptionUrl:''};
          globalThis.__agyPlatform='darwin';
          (()=>{
          \(try Resources.script("dashboard.mjs"))
          \(try Resources.script("cache.mjs"))
          \(try Resources.script("account-helpers.mjs"))
          \(try Resources.script("zh-tw.mjs"))
          globalThis.__agyToZhTw=toZhTw;
          globalThis.__agyDashboard={modelIdentity,timestampToMs,resolveWeeklyQuotaWindow,dateRange,summarizeRequests,subscriptionIdentity,cacheObservation,distributionModels,summarizeDevices,distributionDevices,projectIdentity,summarizeProjects,distributionProjects,annotateCacheAnomalies,isBufferedTailFlush,resolveRequestSpeed,robustPeakTps};
          globalThis.__agyAccounts={resolveCurrentAccount,quotaGroupMeta,resolveModelQuotaGroup,accountBucketStatus,summarizeAccountQuota,formatRelativeTime,formatResetCountdown,formatCompactCountdown,accountInitials,selectAutoSwitchCandidate};
          })();
          (()=>{
          \(try Resources.script("remote-path.mjs"))
          globalThis.__agyResolveRemotePath=resolveRemotePosixPath;
          })();
          (()=>{
          \(try ["dashboard.mjs", "context.mjs", "progress-core.mjs", "request-events.mjs", "session-core.mjs", "pricing-core.mjs", "subagents.mjs", "session-pricing.mjs"].map(Resources.script).joined(separator: "\n"))
          (()=>{
          \(try Resources.script("session-markdown.mjs"))
          globalThis.__agyFormatMarkdown={formatConversationMarkdown,buildExportFilename};
          })();
          \(try Resources.string("presentation.js"))
          })();
          \(try Resources.string("native-bindings.js"))
          globalThis.__agyNativeBootPending=true;
          (function boot(){
            if(!document.head||!document.body||!globalThis.ReactDOM?.createRoot||!globalThis.createFileRoute){setTimeout(boot,100);return;}
            try{
              globalThis.__agyPowertools?.dispose();
              const resolved=globalThis.__agyResolveNativeBindings(\(try json(names)));
              globalThis.__agyNativeBindings=resolved.bindings;
              globalThis.__agyNativeBindingNames=resolved.names;
              delete globalThis.__agyCompatibilityError;
              (function({\(aliases)}){
                \(scripts)
              })(resolved.bindings);
            }catch(error){globalThis.__agyCompatibilityError=error.message;console.error(error);}
            finally{delete globalThis.__agyNativeBootPending;}
          })();
        }
        """
    }

    static func swarmI18n(paths: Paths, settings: Settings) throws -> String {
        let current = settings.value
        let enabled = current["enabled"] as? Bool != false
        let language = languages[text(current["language"])] != nil ? text(current["language"]) : "zh-CN"
        let initial: Object = ["enabled": enabled, "language": language]
        let zhTw = try Resources.script("zh-tw.mjs")
        let i18n = try Resources.script("native-i18n.js")
        return """
        if(/^plugin:\\/\\/swarm--swarm_board-/i.test(location.href)){
          globalThis.__agyInitialSettings=\(try json(initial));
          globalThis.__agyLanguages=\(try json(languages));
          globalThis.__agyLocalePack=\(try json(locale(language)));
          globalThis.__agyCustomI18n=\(try json(custom(paths: paths, language: language)));
          (()=>{\(zhTw)
          globalThis.__agyToZhTw=toZhTw;})();
          \(i18n)
          globalThis.__agyLocalization?.apply(globalThis.__agyInitialSettings.enabled?globalThis.__agyInitialSettings.language:'en',false);
        }
        """
    }
}
