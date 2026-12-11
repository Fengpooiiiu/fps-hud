import SwiftUI
import UIKit

/// 颜色随夜间/白天切换。夜间是图标那套近黑 + 淡网格 + 底部打光；
/// 白天换成浅灰底、深色网格、打光减弱。
struct Theme {

    // MARK: - Accent

    /// 青色。夜间亮一点，白天压深一档，白底上才看得清。
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.369, green: 0.886, blue: 1.000, alpha: 1)
            : UIColor(red: 0.055, green: 0.494, blue: 0.678, alpha: 1)
    })

    static let good = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.42, green: 0.86, blue: 0.55, alpha: 1)
            : UIColor(red: 0.13, green: 0.55, blue: 0.28, alpha: 1)
    })

    static let warn = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.00, green: 0.69, blue: 0.32, alpha: 1)
            : UIColor(red: 0.72, green: 0.42, blue: 0.00, alpha: 1)
    })

    // MARK: - Surfaces

    /// 页面底色：夜间取自图标里的近黑，白天一块浅灰。
    static let background = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.027, green: 0.027, blue: 0.039, alpha: 1)
            : UIColor(red: 0.945, green: 0.951, blue: 0.967, alpha: 1)
    })

    /// 网格线。夜里白线，白天黑线。
    static let gridColor = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.070)
            : UIColor.black.withAlphaComponent(0.060)
    })

    /// 网格底部那层渐亮的光。夜里白光，白天压到几乎看不见。
    static let gridGlow = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.085)
            : UIColor.black.withAlphaComponent(0.025)
    })

    /// 玻璃卡上的细字。
    static let hairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.10)
            : UIColor.black.withAlphaComponent(0.08)
    })
}
