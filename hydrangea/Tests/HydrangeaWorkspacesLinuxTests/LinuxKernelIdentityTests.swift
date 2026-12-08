#if os(Linux)
import Foundation
import HydrangeaWorkspacesLinux
import Testing

@Suite("Kernel command line and the gate writer parameter")
struct LinuxKernelIdentityTests {
    @Test func writerValidationMirrorsTheKernel() {
        let accepted = LinuxGateWriterParameter.acceptedPath
        #expect(accepted("/system.slice/hydrangead.service") == "/system.slice/hydrangead.service")
        #expect(accepted("/hgw/") == "/hgw")
        #expect(accepted("/hgw///") == "/hgw")
        #expect(accepted("/") == nil)
        #expect(accepted("//") == nil)
        #expect(accepted("") == nil)
        #expect(accepted("hgw") == nil)
        #expect(accepted("/a//b") == nil)
        #expect(accepted("/a/./b") == nil)
        #expect(accepted("/a/../b") == nil)
        #expect(accepted("/..") == nil)
        #expect(accepted("/.hidden") == "/.hidden")
        let longest = "/" + String(repeating: "a", count: 254)
        #expect(accepted(longest) == longest)
        #expect(accepted(longest + "a") == nil)
    }

}
#endif
