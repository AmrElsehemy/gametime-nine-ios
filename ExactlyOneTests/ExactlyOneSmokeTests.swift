import Testing
import Foundation
import GameTimeCore
@testable import ExactlyOne

@Test func gameTimeKitIsConnected() {
    #expect(!GameTimeKit.version.isEmpty)
}

@Test func approvedPublicDisplayNameIsBundled() {
    #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == "Exactly One")
    #expect(Bundle.main.bundleIdentifier == "ai.knowlly.exactlyone")
}

@Test(arguments: [
    CGSize(width: 320, height: 568), // iPhone SE, Display Zoom
    CGSize(width: 320, height: 693), // iPhone mini, Display Zoom
    CGSize(width: 375, height: 667), // iPhone SE
    CGSize(width: 375, height: 812),
    CGSize(width: 402, height: 874),
    CGSize(width: 440, height: 956),
    CGSize(width: 744, height: 1133),
    CGSize(width: 1032, height: 1376)
])
func boardNeverOverlapsHeaderOrFooter(size: CGSize) {
    let layout = ExactlyOneSceneLayout(size: size)
    let halfPlate = (layout.boardSide + ExactlyOneSceneLayout.platePadding) / 2
    let footerTop = layout.footerY + ExactlyOneSceneLayout.modeRowOffset
        + ExactlyOneSceneLayout.buttonHeight / 2

    #expect(layout.boardSide > 0)
    #expect(layout.boardCenterY + halfPlate <= layout.focusHUDY - 8)
    #expect(layout.boardCenterY - halfPlate >= footerTop + 8)
    #expect(layout.modeButtonWidth < size.width * 0.38)
    #expect(layout.controlButtonWidth < size.width * 0.26)
}

@Test(arguments: [
    CGSize(width: 375, height: 812),
    CGSize(width: 402, height: 874),
    CGSize(width: 440, height: 956),
    CGSize(width: 1032, height: 1376)
])
func tallScreensKeepTheirOriginalBoardLayout(size: CGSize) {
    let layout = ExactlyOneSceneLayout(size: size)
    #expect(layout.headerLift == 0)
    #expect(layout.boardSide == min(size.width - 36, size.height * 0.54, 470))
    #expect(layout.boardCenterY == size.height * 0.53)
}
