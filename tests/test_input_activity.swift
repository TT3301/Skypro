import Foundation

@main
struct TestInputActivity {
    @MainActor
    static func main() {
        let session = InputActivity()
        session.update(ready: false, inputEnabled: true)
        precondition(session.token == nil)
        session.update(ready: true, inputEnabled: true)
        guard let first = session.token else { fatalError("Missing activity") }
        for _ in 0..<1000 {
            session.update(ready: true, inputEnabled: true)
            precondition(session.token === first)
        }
        session.update(ready: false, inputEnabled: true)
        precondition(session.token == nil)
        session.update(ready: true, inputEnabled: true)
        precondition(session.token != nil && session.token !== first)
        session.update(ready: true, inputEnabled: false)
        precondition(session.token == nil)
        session.update(ready: true, inputEnabled: true)
        session.stop()
        session.stop()
        precondition(session.token == nil)
        print("[PASS] Input activity follows readiness, enablement and shutdown")
    }
}
