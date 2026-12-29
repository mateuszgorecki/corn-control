import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// How a browser's scripting dictionary reaches the tab the user is looking at.
public enum TabAccess: String, Hashable, Sendable {
    /// Chromium style: `URL of active tab of window 1`.
    case activeTab = "active tab"
    /// WebKit style: `URL of current tab of window 1`.
    case currentTab = "current tab"
}

/// The Apple Event codes tier 1 needs, read from a browser's scripting definition. With them the agent
/// builds object specifiers itself and sends events to one process, never through AppleScript terminology.
public struct TabDictionary: Hashable, Sendable {
    public var access: TabAccess
    /// Class code of `window` (`cwin` unless the dictionary redefines it).
    public var windowClass: String
    /// Class code of `tab`, e.g. `bTab`.
    public var tabClass: String
    /// Code of the window's `active tab` / `current tab` property.
    public var visibleTab: String
    /// Code of the tab's `URL` property, e.g. `pURL` or `URL `.
    public var url: String

    public init(access: TabAccess, windowClass: String = "cwin", tabClass: String, visibleTab: String, url: String) {
        self.access = access
        self.windowClass = windowClass
        self.tabClass = tabClass
        self.visibleTab = visibleTab
        self.url = url
    }
}

/// Tier-1 capability detection from an app's scripting definition (`.sdef`).
public enum ScriptingDictionary {
    /// `nil` unless the dictionary has a `tab` class with a writable `URL` property and a window property
    /// `active tab` or `current tab`, all with four-character codes.
    public static func tabDictionary(sdef: Data) -> TabDictionary? {
        let reader = SdefReader()
        let parser = XMLParser(data: sdef)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse() else { return nil }
        guard let url = reader.properties["tab"]?["url"], !reader.readOnly.contains("tab.url"), let tabClass = reader.classCodes["tab"] else { return nil }
        let window = reader.properties["window", default: [:]]
        let windowClass = reader.classCodes["window"] ?? "cwin"
        for access in [TabAccess.activeTab, .currentTab] {
            if let code = window[access.rawValue] {
                return TabDictionary(access: access, windowClass: windowClass, tabClass: tabClass, visibleTab: code, url: url)
            }
        }
        return nil
    }

    /// The tab access style alone.
    public static func tabAccess(sdef: Data) -> TabAccess? { tabDictionary(sdef: sdef)?.access }

    /// Tier-1 capability of the app bundle at `app`, from the dictionary its `OSAScriptingDefinition` names.
    public static func tabDictionary(ofApp app: URL) -> TabDictionary? {
        guard let bundle = Bundle(url: app),
              let name = bundle.object(forInfoDictionaryKey: "OSAScriptingDefinition") as? String,
              let sdef = bundle.url(forResource: (name as NSString).deletingPathExtension,
                                    withExtension: (name as NSString).pathExtension.isEmpty ? "sdef" : (name as NSString).pathExtension),
              let data = try? Data(contentsOf: sdef)
        else { return nil }
        return tabDictionary(sdef: data)
    }
}

/// Collects property codes per class (names lowercased), merging `class-extension` elements into the
/// class they extend. Codes that are not exactly four bytes are ignored.
private final class SdefReader: NSObject, XMLParserDelegate {
    var properties: [String: [String: String]] = [:]
    var classCodes: [String: String] = [:]
    /// `class.property` names declared `access="r"`.
    var readOnly: Set<String> = []
    private var classStack: [String?] = []

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        switch element {
        case "class":
            let name = attributes["name"]?.lowercased()
            if let name, let code = attributes["code"], code.utf8.count == 4 { classCodes[name] = code }
            classStack.append(name)
        case "class-extension":
            classStack.append(attributes["extends"]?.lowercased())
        case "property":
            if let cls = classStack.last ?? nil, let name = attributes["name"]?.lowercased(),
               let code = attributes["code"], code.utf8.count == 4 {
                properties[cls, default: [:]][name] = code
                if attributes["access"] == "r" { readOnly.insert("\(cls).\(name)") } else { readOnly.remove("\(cls).\(name)") }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "class" || element == "class-extension", !classStack.isEmpty { classStack.removeLast() }
    }
}
