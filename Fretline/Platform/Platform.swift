import SwiftUI
#if os(iOS)
import UIKit
typealias PlatformViewRepresentable = UIViewRepresentable
#else
import AppKit
typealias PlatformViewRepresentable = NSViewRepresentable
#endif

/// Pequeñas diferencias entre iPadOS y macOS, para que las vistas sean las mismas.
enum Clipboard {
    static var string: String? {
        #if os(iOS)
        UIPasteboard.general.string
        #else
        NSPasteboard.general.string(forType: .string)
        #endif
    }
}

extension View {
    /// Campo para pegar URLs: sin mayúsculas automáticas ni autocorrección.
    func urlInput() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
        #else
        self.autocorrectionDisabled()
        #endif
    }

    /// En macOS `Form` usa columnas (etiqueta | campo); el estilo agrupado se ve como en el iPad.
    func platformFormStyle() -> some View {
        #if os(macOS)
        self.formStyle(.grouped)
        #else
        self
        #endif
    }

    func inlineNavigationTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// En macOS las hojas se ajustan al contenido y salen muy pequeñas: les damos un tamaño cómodo.
    func sheetSize(width: CGFloat = 480, height: CGFloat = 300) -> some View {
        #if os(macOS)
        self.frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height)
        #else
        self
        #endif
    }
}

enum Device {
    /// iPhone: pantalla pequeña, la interfaz se compacta (solo horizontal)
    static var isPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }
}

extension View {
    /// iPhone/iPad: botón en la barra superior para ocultar el teclado mientras está en pantalla;
    /// deslizar la lista también lo oculta. En Mac no hace nada.
    func hideKeyboardButton() -> some View {
        #if os(iOS)
        modifier(HideKeyboardButton())
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct HideKeyboardButton: ViewModifier {
    @State private var keyboardVisible = false

    func body(content: Content) -> some View {
        content
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                if keyboardVisible {
                    ToolbarItem(placement: .topBarTrailing) { button }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                keyboardVisible = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                keyboardVisible = false
            }
    }

    private var button: some View {
        Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        .help("Hide the keyboard")
    }
}
#endif
