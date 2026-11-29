import CoreGraphics

extension DockGeometry {
    /// This screen with a Dock of `tileSize` resting centred on its own edge, `iconCount` icons long: what the
    /// demo's `--dock-tile-size` previews. The bar runs along the bottom for a bottom Dock and down the side for
    /// a left or right one, so side placement is previewed with side geometry.
    public func simulatingDock(tileSize: CGFloat, iconCount: Int = 20) -> DockGeometry {
        var geometry = self
        geometry.preferences.tileSize = tileSize
        let thickness = tileSize + 20
        let margin: CGFloat = 5
        let preferredLength = CGFloat(max(1, iconCount)) * (tileSize + 4) + 20
        let screen = self.screenFrame
        switch self.preferences.edge {
        case .bottom:
            let length = min(screen.width - 80, preferredLength)
            geometry.dockBarFrame = CGRect(
                x: screen.midX - length / 2,
                y: screen.minY + margin,
                width: length,
                height: thickness)
        case .left, .right:
            let length = min(screen.height - 80, preferredLength)
            let x = self.preferences.edge == .left
                ? screen.minX + margin
                : screen.maxX - margin - thickness
            geometry.dockBarFrame = CGRect(x: x, y: screen.midY - length / 2, width: thickness, height: length)
        }
        return geometry
    }
}
