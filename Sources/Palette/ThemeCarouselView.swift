import AppKit
import ImageIO
import SwiftUI

/// In-memory cache of decoded wallpaper images and downsampled picker thumbnails.
/// Full-resolution wallpapers (maxPixelSize == nil) and thumbnails are keyed separately so the
/// full-screen window background stays sharp while the 22-item theme carousel decodes fast.
final class ThemeImageCache {
    static let shared = ThemeImageCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 72
        return c
    }()

    private let queue = DispatchQueue(label: "dev.danny.quickterm.image-cache",
                                      qos: .userInitiated,
                                      attributes: .concurrent)

    private func key(for url: URL, maxPixelSize: CGFloat?) -> NSString {
        let bucket = maxPixelSize.map { Int($0.rounded()) } ?? 0
        return "\(url.path)#\(bucket)" as NSString
    }

    func cachedImage(for url: URL, maxPixelSize: CGFloat? = nil) -> NSImage? {
        cache.object(forKey: key(for: url, maxPixelSize: maxPixelSize))
    }

    func load(url: URL, maxPixelSize: CGFloat? = nil, completion: @escaping (NSImage?) -> Void) {
        let cacheKey = key(for: url, maxPixelSize: maxPixelSize)
        if let hit = cache.object(forKey: cacheKey) {
            completion(hit)
            return
        }
        queue.async { [weak self] in
            let image = Self.decode(url: url, maxPixelSize: maxPixelSize)
            if let image {
                self?.cache.setObject(image, forKey: cacheKey)
            }
            DispatchQueue.main.async {
                completion(image)
            }
        }
    }

    func prefetch(urls: [URL], maxPixelSize: CGFloat) {
        for url in urls {
            let cacheKey = key(for: url, maxPixelSize: maxPixelSize)
            if cache.object(forKey: cacheKey) != nil { continue }
            queue.async { [weak self] in
                guard let self, self.cache.object(forKey: cacheKey) == nil else { return }
                if let image = Self.decode(url: url, maxPixelSize: maxPixelSize) {
                    self.cache.setObject(image, forKey: cacheKey)
                }
            }
        }
    }

    private static func decode(url: URL, maxPixelSize: CGFloat?) -> NSImage? {
        guard let maxPixelSize, maxPixelSize > 0 else {
            return NSImage(contentsOf: url)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return NSImage(contentsOf: url)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

/// Parallelogram mask and border shape used for Omarchy-style slanted theme slices.
/// Clipping to a parallelogram rather than applying a shear transform keeps wallpaper imagery
/// undistorted and guarantees parallel diagonal seams between adjacent slices.
struct ParallelogramSliceShape: Shape {
    var slant: CGFloat

    var animatableData: CGFloat {
        get { slant }
        set { slant = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let s = min(max(0, slant), rect.width * 0.48)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + s, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - s, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Horizontal Omarchy-style skewed slices theme carousel.
/// The focused theme expands into a wide wallpaper preview centered in the viewport while adjacent
/// themes remain narrow slanted strips; moving selection smoothly slides the track and updates the
/// live theme in place.
struct ThemeCarouselView: View {
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject private var i18n: Localization
    @ObservedObject var model: WorkspaceModel
    /// Single click on an unselected slice previews it; clicking the already-selected slice
    /// confirms and saves it.
    let onSelect: (Int) -> Void

    @State private var hoveredIndex: Int?
    @State private var hasAppeared = false

    private static let thumbnailPixelSize: CGFloat = 760
    private static let swatchKeys = [
        "red", "yellow", "green", "cyan", "blue", "magenta", "foreground", "accent",
    ]

    var body: some View {
        GeometryReader { geo in
            let themes = theme.themes
            let count = themes.count
            let clamped = count > 0 ? min(max(model.panelSelection, 0), count - 1) : 0
            let viewportWidth = min(max(geo.size.width * 0.92, 360), 1160)
            let sliceHeight = min(260, max(175, geo.size.height * 0.34))
            let slant = round(sliceHeight * 0.16)
            let gap: CGFloat = 8
            let sliceVisibleWidth: CGFloat = geo.size.width < 760 ? 44 : 56
            let expandedVisibleWidth: CGFloat = min(380, max(220, viewportWidth * 0.36))

            let step = sliceVisibleWidth + gap
            let totalWidth = CGFloat(max(0, count - 1)) * step + expandedVisibleWidth + slant
            let selectedCenter = CGFloat(clamped) * step + (expandedVisibleWidth + slant) / 2
            let trackOffsetX = totalWidth / 2 - selectedCenter

            VStack(spacing: 16) {
                ZStack {
                    HStack(spacing: gap - slant) {
                        ForEach(Array(themes.enumerated()), id: \.element.id) { index, item in
                            let isSelected = index == clamped
                            let isHovered = hoveredIndex == index
                            let visibleWidth = isSelected ? expandedVisibleWidth : sliceVisibleWidth

                            ThemeSliceCard(
                                item: item,
                                isSelected: isSelected,
                                isHovered: isHovered,
                                width: visibleWidth + slant,
                                expandedImageWidth: expandedVisibleWidth + slant,
                                height: sliceHeight,
                                slant: slant,
                                fallbackAccent: theme.accent
                            )
                            .zIndex(isSelected ? 10 : (isHovered ? 2 : 1))
                            .onHover { inside in
                                if inside {
                                    hoveredIndex = index
                                } else if hoveredIndex == index {
                                    hoveredIndex = nil
                                }
                            }
                            .onTapGesture {
                                onSelect(index)
                            }
                        }
                    }
                    .offset(x: trackOffsetX)
                    .animation(
                        hasAppeared ? .spring(response: 0.24, dampingFraction: 0.86) : nil,
                        value: clamped
                    )
                }
                .frame(width: viewportWidth, height: sliceHeight + 52)
                .clipped()
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.06),
                            .init(color: .black, location: 0.94),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )

                if themes.indices.contains(clamped) {
                    captionBar(for: themes[clamped], index: clamped, total: count)
                }

                hintPill
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .opacity(hasAppeared ? 1 : 0)
            .scaleEffect(hasAppeared ? 1 : 0.97)
            .onAppear {
                let urls = themes.compactMap { $0.backgroundURLs.first }
                ThemeImageCache.shared.prefetch(urls: urls, maxPixelSize: Self.thumbnailPixelSize)
                withAnimation(.easeOut(duration: 0.16)) {
                    hasAppeared = true
                }
            }
        }
    }

    private func captionBar(for item: Theme, index: Int, total: Int) -> some View {
        HStack(spacing: 14) {
            HStack(spacing: 8) {
                Text(item.displayName)
                    .font(.custom("Monaco", size: 15))
                    .foregroundStyle(theme.foreground)
                if item.isLight {
                    Text(i18n("palette.theme.light-badge"))
                        .font(.custom("Monaco", size: 11))
                        .foregroundStyle(theme.foreground.opacity(0.65))
                }
            }

            HStack(spacing: 2) {
                ForEach(Self.swatchKeys, id: \.self) { key in
                    Rectangle()
                        .fill(item.color(key) ?? .clear)
                        .frame(width: 10, height: 14)
                }
            }

            Text("\(index + 1) / \(total)")
                .font(.custom("Monaco", size: 12))
                .monospacedDigit()
                .foregroundStyle(theme.foreground.opacity(0.55))
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 16)
        .background(OverlayPanelBackground(baseOpacity: 0.92))
        .clipped()
        .overlay(Rectangle().stroke(theme.accent, lineWidth: 1.5))
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
    }

    private var hintPill: some View {
        Text(i18n("palette.theme.hint"))
            .font(.custom("Monaco", size: 11))
            .foregroundStyle(theme.foreground.opacity(0.72))
            .padding(.vertical, 4)
            .padding(.horizontal, 10)
            .background(OverlayPanelBackground(baseOpacity: 0.75))
            .clipped()
    }
}

/// One slanted slice in the theme carousel.
private struct ThemeSliceCard: View {
    let item: Theme
    let isSelected: Bool
    let isHovered: Bool
    let width: CGFloat
    let expandedImageWidth: CGFloat
    let height: CGFloat
    let slant: CGFloat
    let fallbackAccent: Color

    var body: some View {
        let shape = ParallelogramSliceShape(slant: slant)
        let accentColor = item.color("accent") ?? fallbackAccent
        let borderColor: Color = isSelected
            ? accentColor
            : Color.white.opacity(isHovered ? 0.38 : 0.16)

        ZStack {
            // Render the backdrop at the expanded card width so expanding a narrow slice reveals
            // the wallpaper cleanly like a shutter instead of stretching or squishing it.
            Group {
                if let url = item.backgroundURLs.first {
                    WallpaperThumb(url: url, maxPixelSize: 760)
                } else {
                    ThemeFallbackCanvas(item: item)
                }
            }
            .frame(width: expandedImageWidth, height: height)

            if !isSelected {
                Color.black.opacity(isHovered ? 0.22 : 0.44)
                    .animation(.easeOut(duration: 0.15), value: isHovered)

                // A narrow bottom color ribbon lets users scan theme moods across collapsed slices.
                VStack {
                    Spacer()
                    accentColor.opacity(isHovered ? 0.95 : 0.72)
                        .frame(height: 4)
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(shape)
        .overlay(shape.stroke(borderColor, lineWidth: isSelected ? 2.5 : 1))
        .shadow(
            color: .black.opacity(isSelected ? 0.55 : 0.22),
            radius: isSelected ? 20 : 6,
            y: isSelected ? 10 : 3
        )
        .contentShape(shape)
    }
}

/// Procedural palette preview used when a custom user theme has no bundled wallpaper image.
private struct ThemeFallbackCanvas: View {
    let item: Theme

    var body: some View {
        let bg = item.color("background") ?? Palette.background
        let fg = item.color("foreground") ?? Palette.foreground
        let accent = item.color("accent") ?? Palette.accent
        let selection = item.color("selection") ?? accent.opacity(0.35)

        ZStack {
            LinearGradient(
                colors: [bg, selection.opacity(0.6), bg],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(alignment: .leading, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(accent.opacity(0.85))
                    .frame(width: 90, height: 8)
                RoundedRectangle(cornerRadius: 2)
                    .fill(fg.opacity(0.65))
                    .frame(width: 150, height: 6)
                RoundedRectangle(cornerRadius: 2)
                    .fill((item.color("green") ?? fg).opacity(0.75))
                    .frame(width: 120, height: 6)
                RoundedRectangle(cornerRadius: 2)
                    .fill((item.color("cyan") ?? accent).opacity(0.75))
                    .frame(width: 135, height: 6)
                RoundedRectangle(cornerRadius: 2)
                    .fill((item.color("yellow") ?? fg).opacity(0.75))
                    .frame(width: 75, height: 6)
            }
            .padding(24)
        }
    }
}
