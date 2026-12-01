// Gets the Mac App Store provisioning profile for Clasp from the App Store Connect API, into
// Resources/Clasp_Mac_App_Store.provisionprofile (git-ignored). Registers the bundle id
// nl.carpefuturum.clasp and creates the profile when they do not exist yet.
//   swift scripts/mas-profile.swift           create what is missing, then download
//   swift scripts/mas-profile.swift --check   only report what exists; changes nothing
// API key: ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (the .p8), or ~/.appstoreconnect/carpestudia.env.
import CryptoKit
import Foundation

let bundleID = "nl.carpefuturum.clasp", profileName = "Clasp Mac App Store"
let check = CommandLine.arguments.contains("--check")
let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Resources/Clasp_Mac_App_Store.provisionprofile")

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }

var env = ProcessInfo.processInfo.environment
if env["ASC_KEY_ID"] == nil, let text = try? String(contentsOfFile: NSHomeDirectory() + "/.appstoreconnect/carpestudia.env", encoding: .utf8) {
    for line in text.split(separator: "\n") where line.contains("=") && !line.hasPrefix("#") {
        let kv = line.replacingOccurrences(of: "export ", with: "").split(separator: "=", maxSplits: 1).map {
            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        env[kv[0]] = kv[1]
    }
}
guard let keyID = env["ASC_KEY_ID"], let issuer = env["ASC_ISSUER_ID"], let keyPath = env["ASC_KEY_PATH"] else { fail("No App Store Connect API key (see the top of this script).") }
guard let pem = try? String(contentsOfFile: (keyPath as NSString).expandingTildeInPath, encoding: .utf8),
      let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { fail("Cannot read the API key at \(keyPath).") }

func b64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
let now = Int(Date().timeIntervalSince1970)
let head = b64url(try! JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID, "typ": "JWT"]))
let body = b64url(try! JSONSerialization.data(withJSONObject: ["iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"]))
let token = "\(head).\(body)." + b64url(try! key.signature(for: Data("\(head).\(body)".utf8)).rawRepresentation)

func api(_ method: String, _ path: String, _ json: [String: Any]? = nil) -> [String: Any] {
    var req = URLRequest(url: URL(string: "https://api.appstoreconnect.apple.com" + path)!)
    req.httpMethod = method
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let json { req.httpBody = try! JSONSerialization.data(withJSONObject: json); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    var result: (Data?, URLResponse?) = (nil, nil)
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { d, r, _ in result = (d, r); done.signal() }.resume()
    done.wait()
    let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
    guard (200..<300).contains(status), let d = result.0 else { fail("\(method) \(path): HTTP \(status) \(String(data: result.0 ?? Data(), encoding: .utf8) ?? "")") }
    return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
}
func items(_ r: [String: Any]) -> [[String: Any]] { r["data"] as? [[String: Any]] ?? [] }
func attr(_ x: [String: Any], _ k: String) -> Any? { (x["attributes"] as? [String: Any])?[k] }

// 1. The bundle id.
var bundle = items(api("GET", "/v1/bundleIds?filter[identifier]=\(bundleID)")).first { attr($0, "identifier") as? String == bundleID }
if bundle == nil {
    if check { print("Bundle id \(bundleID): not registered."); exit(0) }
    bundle = api("POST", "/v1/bundleIds", ["data": ["type": "bundleIds", "attributes": ["identifier": bundleID, "name": "Clasp", "platform": "MAC_OS"]]])["data"] as? [String: Any]
    print("Registered bundle id \(bundleID).")
} else { print("Bundle id \(bundleID): registered.") }
let bundleRef = bundle!["id"] as! String

// 2. The distribution certificate (Apple Distribution works for Mac apps).
let certs = items(api("GET", "/v1/certificates?limit=200")).filter { ["DISTRIBUTION", "MAC_APP_DISTRIBUTION"].contains(attr($0, "certificateType") as? String ?? "") }
guard let cert = certs.max(by: { (attr($0, "expirationDate") as? String ?? "") < (attr($1, "expirationDate") as? String ?? "") }) else { fail("No Apple Distribution certificate.") }
print("Certificate: \(attr(cert, "displayName") ?? "") (\(attr(cert, "certificateType") ?? ""), until \(String(describing: attr(cert, "expirationDate") ?? "").prefix(10))).")

// 3. The profile.
var profile = items(api("GET", "/v1/profiles?filter[name]=\(profileName.replacingOccurrences(of: " ", with: "%20"))&filter[profileType]=MAC_APP_STORE"))
    .first { attr($0, "profileState") as? String == "ACTIVE" }
if profile == nil {
    if check { print("Profile \(profileName): none active."); exit(0) }
    profile = api("POST", "/v1/profiles", ["data": ["type": "profiles", "attributes": ["name": profileName, "profileType": "MAC_APP_STORE"],
        "relationships": ["bundleId": ["data": ["type": "bundleIds", "id": bundleRef]],
                          "certificates": ["data": [["type": "certificates", "id": cert["id"] as! String]]]]]])["data"] as? [String: Any]
    print("Created profile \(profileName).")
} else { print("Profile \(profileName): active.") }
if check { exit(0) }
guard let content = attr(profile!, "profileContent") as? String, let data = Data(base64Encoded: content) else { fail("The profile has no content.") }
try! data.write(to: out)
print("Wrote \(out.path)")
