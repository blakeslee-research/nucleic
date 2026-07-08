import Foundation
import Virtualization

// Mirrors the exact Virtualization API surface used by MacVMEngine+LinuxConfig / +LinuxProvision, to
// typecheck the API names/signatures without compiling all of NucleicCore. Scratch file — deleted after.
@available(macOS 13.0, *)
func vzcheck(kernel: URL, initrd: URL, rootDisk: URL, consoleLog: URL, dir: URL) throws {
    let config = VZVirtualMachineConfiguration()
    config.platform = VZGenericPlatformConfiguration()

    let bootLoader = VZLinuxBootLoader(kernelURL: kernel)
    bootLoader.initialRamdiskURL = initrd
    bootLoader.commandLine = "console=hvc0 root=/dev/vda rw"
    config.bootLoader = bootLoader

    let attachment = try VZDiskImageStorageDeviceAttachment(url: rootDisk, readOnly: false)
    config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]

    let net = VZVirtioNetworkDeviceConfiguration()
    net.macAddress = VZMACAddress.randomLocallyAdministered()
    net.attachment = VZNATNetworkDeviceAttachment()
    config.networkDevices = [net]

    config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

    let gpu = VZVirtioGraphicsDeviceConfiguration()
    gpu.scanouts = [VZVirtioGraphicsScanoutConfiguration(widthInPixels: 1920, heightInPixels: 1200)]
    config.graphicsDevices = [gpu]

    config.keyboards = [VZUSBKeyboardConfiguration()]
    config.pointingDevices = [VZUSBScreenCoordinatePointingDeviceConfiguration()]

    let console = VZVirtioConsoleDeviceSerialPortConfiguration()
    console.attachment = VZFileSerialPortAttachment(url: consoleLog, append: false)
    config.serialPorts = [console]

    config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    config.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

    let fs = VZVirtioFileSystemDeviceConfiguration(tag: "nucleicshare")
    fs.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: dir, readOnly: true))
    config.directorySharingDevices = [fs]

    try config.validate()
}
