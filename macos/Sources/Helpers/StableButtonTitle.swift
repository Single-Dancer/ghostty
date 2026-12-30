import SwiftUI

/// Measure every localized state so the next button stays under the pointer.
struct StableButtonTitle: View {
    private let title: String
    private let titles: [String]

    init(_ title: String, fitting titles: [String]) {
        self.title = title
        self.titles = titles
    }

    init(title: String, alternate: String, showAlternate: Bool) {
        self.init(showAlternate ? alternate : title, fitting: [title, alternate])
    }

    var body: some View {
        ZStack {
            Text(verbatim: title)
            ForEach(titles.indices, id: \.self) { index in
                Text(verbatim: titles[index]).hidden()
            }
        }
    }
}

extension View {
    /// A temporarily unavailable action still reserves its original space.
    @ViewBuilder
    func hidden(when hidden: Bool) -> some View {
        if hidden {
            self.hidden()
        } else {
            self
        }
    }
}
