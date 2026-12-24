//
//  TandemKitWatchPlugin.swift
//  TandemKit
//
//  The watch loads this kit at run time, as the phone loads its plugins: this is the TandemKit-watchOS bundle's
//  principal class. The phone's plugin (TandemKitPlugin) brings the pump manager's screens; the watch has none.
//

#if os(watchOS)
    import Foundation
    import LoopKit

    @objc(TandemKitWatchPlugin)
    final class TandemKitWatchPlugin: NSObject, PumpManagerPlugin {
        var pumpManagerType: PumpManager.Type? { TandemPumpManager.self }
    }
#endif
