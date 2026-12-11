import SwiftUI
import UIKit

/// Native 设计系统的统一 token（见项目根目录 DESIGN.md）。
/// 全部界面只用这里的颜色、字号、圆角与间距；不要在业务代码里再写色值或圆角常量。
enum Native {

    // MARK: - 颜色

    enum Color {
        /// 画布：#F6F6F4 / #0B0B0D
        static let canvas = UIColor(hex: 0xF6F6F4, darkHex: 0x0B0B0D)
        /// 凹陷填充：#ECECE9 / #2A2A2E
        static let well = UIColor(hex: 0xECECE9, darkHex: 0x2A2A2E)
        /// 细线：#DCDCD8 / #303034
        static let hairline = UIColor(hex: 0xDCDCD8, darkHex: 0x303034)
        /// 墨：#111113 / #F5F5F7
        static let ink = UIColor(hex: 0x111113, darkHex: 0xF5F5F7)
        /// 墨 2：#6E6E73 / #98989F
        static let ink2 = UIColor(hex: 0x6E6E73, darkHex: 0x98989F)
        /// 墨 3：#B4B4B9 / #4A4A50
        static let ink3 = UIColor(hex: 0xB4B4B9, darkHex: 0x4A4A50)
        /// 琥珀：#B4791F / #E9B45C —— 全屏唯一的强调色，2–4 处小标记
        static let tint = UIColor(hex: 0xB4791F, darkHex: 0xE9B45C)
        /// 浅琥珀：#F2C97A / #F3CB84 —— 只做光与主按钮填充
        static let glow = UIColor(hex: 0xF2C97A, darkHex: 0xF3CB84)
        /// 冷雾：#DCE5EB / #141A20
        static let mist = UIColor(hex: 0xDCE5EB, darkHex: 0x141A20)
        /// 风景渐变中段：#F3EFE8 / #141A20
        static let scenicMid = UIColor(hex: 0xF3EFE8, darkHex: 0x141A20)
        /// 奶油圆盘：#FFFBF0
        static let cream = UIColor(hex: 0xFFFBF0)
        /// 玻璃：白 72% / rgba(44,44,48,0.60)
        static let glass = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 44 / 255, green: 44 / 255, blue: 48 / 255, alpha: 0.60)
            : UIColor(white: 1, alpha: 0.72) }
        /// 透玻璃：白 50% / rgba(44,44,48,0.40)，压住风景的面板用
        static let glassClear = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 44 / 255, green: 44 / 255, blue: 48 / 255, alpha: 0.40)
            : UIColor(white: 1, alpha: 0.50) }
        /// 面板边：白 / 白 18%
        static let rim = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: 0.18)
            : UIColor(white: 1, alpha: 1) }
        /// 语义红：#C2452D —— 只作 15pt 文字或 18pt 图标
        static let error = UIColor(hex: 0xC2452D)
        /// 语义绿：#3F7D58 —— 只作 15pt 文字或 18pt 图标
        static let success = UIColor(hex: 0x3F7D58)
    }

    // MARK: - 圆角（8 与 24 之间什么都没有）

    enum Radius {
        /// 绶带、行内图
        static let ribbon: CGFloat = 8
        /// 小块、单行面板、快捷小块
        static let tile: CGFloat = 24
        /// 列表面板
        static let panel: CGFloat = 26
        /// hero 与图表面板、表单
        static let heroPanel: CGFloat = 28
    }

    // MARK: - 间距

    enum Space {
        /// hero / 详情屏页边距
        static let pageHero: CGFloat = 20
        /// 大标题屏页边距
        static let pageList: CGFloat = 16
        /// 面板间距
        static let panelGap: CGFloat = 14
        /// 面板内边距
        static let panelPad: CGFloat = 18
        /// 单行行高
        static let rowHeight: CGFloat = 54
        /// 双行行高
        static let rowTwoLineHeight: CGFloat = 66
    }

    // MARK: - 字体（系统字体；中文 PingFang SC 由系统自动取）

    enum Font {
        /// Hero 数字 96/500
        static let heroFigure = UIFont.systemFont(ofSize: 96, weight: .medium)
        /// 面板数字 64/500
        static let panelFigure = UIFont.systemFont(ofSize: 64, weight: .medium)
        /// 小块数字 36/500
        static let tileFigure = UIFont.systemFont(ofSize: 36, weight: .medium)
        /// 大标题 34/700
        static let largeTitle = UIFont.systemFont(ofSize: 34, weight: .bold)
        /// 关键词 26/600
        static let keyWord = UIFont.systemFont(ofSize: 26, weight: .semibold)
        /// 陈述句 20/600
        static let statement = UIFont.systemFont(ofSize: 20, weight: .semibold)
        /// 行标题 17/400
        static let rowTitle = UIFont.systemFont(ofSize: 17, weight: .regular)
        /// 行值 17/400 等宽数字
        static func rowValue() -> UIFont { .monospacedDigitSystemFont(ofSize: 17, weight: .regular) }
        /// 眉标 17/600
        static let eyebrow = UIFont.systemFont(ofSize: 17, weight: .semibold)
        /// 标签 15/600
        static let label = UIFont.systemFont(ofSize: 15, weight: .semibold)
        /// 面板标题 17/600
        static let panelTitle = UIFont.systemFont(ofSize: 17, weight: .semibold)
        /// 副行 15/400
        static let subline = UIFont.systemFont(ofSize: 15, weight: .regular)
    }

    // MARK: - UIKit：玻璃面板

    /// 玻璃面板：白 72% 填充 + 0.5pt 白边 + 全系统唯一淡阴影。
    /// 内容靠内边距避开圆角；masksToBounds 保持 false 以便阴影透出。
    static func glass(_ view: UIView, radius: CGFloat, clear: Bool = false) {
        view.backgroundColor = clear ? Color.glassClear : Color.glass
        view.layer.cornerRadius = radius
        view.layer.cornerCurve = .continuous
        view.layer.borderColor = Color.rim.cgColor
        view.layer.borderWidth = 0.5
        view.layer.shadowColor = UIColor(hex: 0x111113).cgColor
        view.layer.shadowOpacity = 0.07
        view.layer.shadowRadius = 30
        view.layer.shadowOffset = CGSize(width: 0, height: 10)
    }

    // MARK: - UIKit：按钮

    /// 主按钮：全宽胶囊，50pt 高，glow 填充，墨字。每屏一个。
    static func primaryButton(_ button: UIButton) {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Color.glow
        config.baseForegroundColor = Color.ink
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 15, leading: 24, bottom: 15, trailing: 24)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
            return outgoing
        }
        button.configuration = config
    }

    /// 次按钮：玻璃胶囊，墨字。
    static func secondaryButton(_ button: UIButton) {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Color.glass
        config.baseForegroundColor = Color.ink
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
            return outgoing
        }
        button.configuration = config
    }

    /// 工具栏圆钮：44pt 玻璃圆 + 20pt 墨字形。
    static func toolbarCircleButton(symbol: String, target: Any?, action: Selector) -> UIButton {
        let button = UIButton(type: .system)
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = Color.glass
        config.baseForegroundColor = Color.ink
        config.cornerStyle = .capsule
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium))
        config.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
        button.configuration = config
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 44),
            button.heightAnchor.constraint(equalToConstant: 44),
        ])
        button.layer.cornerRadius = 22
        button.layer.cornerCurve = .continuous
        button.layer.borderColor = Color.rim.cgColor
        button.layer.borderWidth = 0.5
        button.layer.shadowColor = UIColor(hex: 0x111113).cgColor
        button.layer.shadowOpacity = 0.07
        button.layer.shadowRadius = 30
        button.layer.shadowOffset = CGSize(width: 0, height: 10)
        button.addTarget(target, action: action, for: .touchUpInside)
        return button
    }

    // MARK: - UIKit：导航

    /// 顶栏透明：无栏底、无细线，氛围直通状态栏。
    static func transparentNavigationBar(_ navigationBar: UINavigationBar) {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        navigationBar.standardAppearance = appearance
        navigationBar.scrollEdgeAppearance = appearance
        navigationBar.compactAppearance = appearance
        navigationBar.isTranslucent = true
    }

    // MARK: - UIKit：氛围背景

    /// 氛围背景：顶部冷雾 + 右上暖光。放在滚动内容后面，覆盖整屏顶部；
    /// 内容从其上滑过。深色下暖光透明度减半。
    final class AtmosphereView: UIView {
        /// 风景版（hero/详情屏）：580pt 渐变 + 更大暖光；默认安静版 330pt。
        var scenic = false { didSet { setNeedsDisplay() } }

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            contentMode = .redraw
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let context = UIGraphicsGetCurrentContext() else { return }
            let dark = traitCollection.userInterfaceStyle == .dark
            let mist = Color.mist.resolvedColor(with: traitCollection)
            let glow = Color.glow.resolvedColor(with: traitCollection)
            let width = bounds.width
            let mistHeight: CGFloat = scenic ? 580 : 330

            // 冷雾：顶部垂直渐变
            let mistColors: [CGColor]
            let mistLocations: [CGFloat]
            if scenic {
                mistColors = [mist.cgColor,
                              Color.scenicMid.resolvedColor(with: traitCollection).cgColor,
                              Color.canvas.resolvedColor(with: traitCollection).cgColor]
                mistLocations = [0, 0.56, 0.82]
            } else {
                mistColors = [mist.withAlphaComponent(0.9).cgColor, mist.withAlphaComponent(0).cgColor]
                mistLocations = [0, 1]
            }
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: mistColors as CFArray, locations: mistLocations) {
                context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0),
                                           end: CGPoint(x: 0, y: mistHeight), options: [])
            }

            // 暖光：径向渐变，中心在 92% 宽、85pt 高处
            let glowCenter = CGPoint(x: width * 0.92, y: 85)
            let glowRadius: CGFloat = scenic ? max(width / 2, 200) : 250
            let glowAlpha: CGFloat = dark ? 0.5 : 1
            let glowColors: [CGColor]
            let glowLocations: [CGFloat]
            if scenic {
                glowColors = [glow.withAlphaComponent(0.55 * glowAlpha).cgColor,
                              glow.withAlphaComponent(0.16 * glowAlpha).cgColor,
                              glow.withAlphaComponent(0).cgColor]
                glowLocations = [0, 0.33, 1]
            } else {
                glowColors = [glow.withAlphaComponent(0.34 * glowAlpha).cgColor,
                              glow.withAlphaComponent(0).cgColor]
                glowLocations = [0, 1]
            }
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: glowColors as CFArray, locations: glowLocations) {
                context.drawRadialGradient(gradient, startCenter: glowCenter, startRadius: 0,
                                           endCenter: glowCenter, endRadius: glowRadius, options: [])
            }

            // 风景版：暖光中心一枚 30pt 奶油圆盘
            if scenic {
                let discColors = [Color.cream.withAlphaComponent(0.9).cgColor,
                                  Color.cream.withAlphaComponent(0).cgColor] as CFArray
                if let disc = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                         colors: discColors, locations: [0, 1]) {
                    context.drawRadialGradient(disc, startCenter: glowCenter, startRadius: 0,
                                               endCenter: glowCenter, endRadius: 30, options: [])
                }
            }
        }
    }

    // MARK: - UIKit：列表分组

    /// 行在分组里的位置，决定玻璃底的圆角朝向。
    enum SectionPosition { case top, middle, bottom, single }

    /// 列表分组的玻璃底：26pt 圆角只在分组外侧，0.5pt 白边；
    /// 阴影只放在末行底边，整组共用一个淡影。
    static func sectionBackground(position: SectionPosition) -> UIView {
        let view = UIView()
        view.backgroundColor = Color.glass
        view.layer.cornerRadius = position == .middle ? 0 : Radius.panel
        view.layer.cornerCurve = .continuous
        switch position {
        case .top: view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        case .middle: view.layer.maskedCorners = []
        case .bottom: view.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        case .single: view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        }
        view.layer.borderColor = Color.rim.cgColor
        view.layer.borderWidth = 0.5
        if position == .bottom || position == .single {
            view.layer.shadowColor = UIColor(hex: 0x111113).cgColor
            view.layer.shadowOpacity = 0.07
            view.layer.shadowRadius = 30
            view.layer.shadowOffset = CGSize(width: 0, height: 10)
        }
        return view
    }

    /// 0.5pt 行分隔线（左缩进由调用方约束；面板内为 60pt）。
    static func hairline() -> UIView {
        let view = UIView()
        view.backgroundColor = Color.hairline
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return view
    }
}

// MARK: - SwiftUI

extension Color {
    static let nativeCanvas = Color(uiColor: Native.Color.canvas)
    static let nativeWell = Color(uiColor: Native.Color.well)
    static let nativeHairline = Color(uiColor: Native.Color.hairline)
    static let nativeInk = Color(uiColor: Native.Color.ink)
    static let nativeInk2 = Color(uiColor: Native.Color.ink2)
    static let nativeInk3 = Color(uiColor: Native.Color.ink3)
    static let nativeTint = Color(uiColor: Native.Color.tint)
    static let nativeGlow = Color(uiColor: Native.Color.glow)
    static let nativeMist = Color(uiColor: Native.Color.mist)
    static let nativeGlass = Color(uiColor: Native.Color.glass)
    static let nativeGlassClear = Color(uiColor: Native.Color.glassClear)
}

extension View {
    /// 玻璃面板：圆角 + 白边 + 唯一淡阴影。
    func nativeGlass(radius: CGFloat = Native.Radius.panel) -> some View {
        background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(Color(uiColor: Native.Color.glass))
        )
        .overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(Color.white.opacity(0.8), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.07), radius: 30, x: 0, y: 10)
    }
}

/// 主按钮：glow 填充胶囊，墨字。
struct NativePrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundColor(Color(uiColor: Native.Color.ink))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Color(uiColor: Native.Color.glow), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

/// 次按钮：玻璃胶囊，墨字。
struct NativeSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundColor(Color(uiColor: Native.Color.ink))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Color(uiColor: Native.Color.glass), in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

// MARK: - UIColor

extension UIColor {
    /// 0xRRGGBB；传 darkHex 时按浅/深色自动切换。
    convenience init(hex: UInt32, darkHex: UInt32? = nil) {
        func components(_ value: UInt32) -> (CGFloat, CGFloat, CGFloat) {
            (CGFloat((value >> 16) & 0xFF) / 255,
             CGFloat((value >> 8) & 0xFF) / 255,
             CGFloat(value & 0xFF) / 255)
        }
        let (r, g, b) = components(hex)
        if let darkHex {
            let (dr, dg, db) = components(darkHex)
            self.init { $0.userInterfaceStyle == .dark
                ? UIColor(red: dr, green: dg, blue: db, alpha: 1)
                : UIColor(red: r, green: g, blue: b, alpha: 1) }
        } else {
            self.init(red: r, green: g, blue: b, alpha: 1)
        }
    }
}
