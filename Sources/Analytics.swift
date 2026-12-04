import Foundation
import TelemetryDeck

/// Privacy-safe, anonymous usage signals. Never include screen content, OCR text, queries or personal data.
enum Analytics {
    static let appID = "622F4EC7-B784-401B-BA58-C7A42E1A5B7D"
    static let namespace = "com.loopsearch"

    static func start() {
        let config = TelemetryDeck.Config(appID: appID, namespace: namespace)
        TelemetryDeck.initialize(config: config)
    }

    static func signal(_ name: String, parameters: [String: String] = [:]) {
        TelemetryDeck.signal(name, parameters: parameters)
    }
}

#if arch(x86_64)
// The installed Command Line Tools ship libswiftCompatibility56 without an x86_64 slice;
// this stub satisfies the force-load reference emitted by the SDK's old deployment target.
@_cdecl("_swift_FORCE_LOAD_$_swiftCompatibility56")
func _loopSearchCompat56Stub() {}
#endif
