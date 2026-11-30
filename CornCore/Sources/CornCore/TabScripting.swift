import Foundation

/// How a browser's scripting dictionary reaches the tab the user is looking at.
public enum TabAccess: String, Hashable, Sendable {
    /// Chromium style: `URL of active tab of window 1`.
    case activeTab = "active tab"
    /// WebKit style: `URL of current tab of window 1`.
    case currentTab = "current tab"
}

/// Tier-1 capability detection from an app's scripting definition (`.sdef`).
public enum ScriptingDictionary {
    /// `nil` unless the dictionary has a `tab` class with a `URL` property and a window property
    /// `active tab` or `current tab`.
    public static func tabAccess(sdef: Data) -> TabAccess? {
        let reader = SdefReader()
        let parser = XMLParser(data: sdef)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse() else { return nil }
        guard reader.properties["tab", default: []].contains("url") else { return nil }
        let window = reader.properties["window", default: []]
        if window.contains(TabAccess.activeTab.rawValue) { return .activeTab }
        if window.contains(TabAccess.currentTab.rawValue) { return .currentTab }
        return nil
    }
}

/// Collects property names per class (lowercased), merging `class-extension` elements into the class they extend.
private final class SdefReader: NSObject, XMLParserDelegate {
    var properties: [String: Set<String>] = [:]
    private var classStack: [String?] = []

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        switch element {
        case "class":
            classStack.append(attributes["name"]?.lowercased())
        case "class-extension":
            classStack.append(attributes["extends"]?.lowercased())
        case "property":
            if let cls = classStack.last ?? nil, let name = attributes["name"]?.lowercased() {
                properties[cls, default: []].insert(name)
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        if element == "class" || element == "class-extension", !classStack.isEmpty { classStack.removeLast() }
    }
}

/// AppleScript source for one tier-1 browser. Compiled once by the agent; its handlers are called with
/// parameters, so no URL is ever pasted into source.
public enum TabScript {
    /// Handler names (lowercase, as AppleScript stores them).
    public static let frontURL = "fronturl"
    public static let allURLs = "allurls"
    public static let replaceFront = "replacefront"
    public static let replaceTab = "replacetab"

    /// `fronturl()` → URL of the front window's visible tab or "";
    /// `allurls()` → a list per window of tab URLs;
    /// `replacefront(old, new)` and `replacetab(w, t, old, new)` set a tab's URL only if it still is `old`,
    /// and return whether they did.
    public static func source(bundleID: String, access: TabAccess) -> String {
        let id = bundleID.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "")
        let tab = access.rawValue
        return """
        on \(frontURL)()
            tell application id "\(id)"
                if (count of windows) is 0 then return ""
                set u to URL of \(tab) of window 1
                if u is missing value then return ""
                return u
            end tell
        end \(frontURL)

        on \(allURLs)()
            tell application id "\(id)"
                return URL of every tab of every window
            end tell
        end \(allURLs)

        on \(replaceFront)(oldURL, newURL)
            tell application id "\(id)"
                if (count of windows) is 0 then return false
                if URL of \(tab) of window 1 is not oldURL then return false
                set URL of \(tab) of window 1 to newURL
                return true
            end tell
        end \(replaceFront)

        on \(replaceTab)(w, t, oldURL, newURL)
            tell application id "\(id)"
                if URL of tab t of window w is not oldURL then return false
                set URL of tab t of window w to newURL
                return true
            end tell
        end \(replaceTab)
        """
    }
}
