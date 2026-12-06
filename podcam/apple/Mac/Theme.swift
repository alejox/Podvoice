import SwiftUI

/// Identidad visual de Podcam (tema oscuro siempre).
enum Theme {
    static let background = Color(hex: 0x0D0E10)
    static let panel = Color(hex: 0x16171A)
    static let elevated = Color(hex: 0x1F2125)
    static let border = Color(hex: 0x2A2C31)
    static let text = Color(hex: 0xECECEE)
    static let secondary = Color(hex: 0xA0A3AB)
    static let accent = Color(hex: 0xFF5A4F)
    static let accentSoft = Color(hex: 0xFF8A82)
    static let green = Color(hex: 0x3DD68C)
    static let amber = Color(hex: 0xFEBC2E)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: 1)
    }
}

/// Numeros con coma decimal, como en el resto de la interfaz.
enum Fmt {
    static func decimal(_ value: Double, _ digits: Int) -> String {
        String(format: "%.\(digits)f", value).replacingOccurrences(of: ".", with: ",")
    }

    /// "0,5×", "1×", "2×".
    static func zoom(_ factor: Double) -> String {
        if abs(factor - factor.rounded()) < 0.05 { return "\(Int(factor.rounded()))×" }
        return decimal(factor, 1) + "×"
    }

    /// "+12", "0", "-8".
    static func signed(_ value: Int) -> String { value > 0 ? "+\(value)" : "\(value)" }
}

/// Titulo de seccion en mayusculas pequenas.
struct SectionTitle: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .kerning(0.6)
            .foregroundColor(Theme.secondary)
    }
}

/// Punto de estado de 8 px.
struct StatusDot: View {
    let color: Color

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
    }
}

/// Boton de la interfaz: fondo elevado con borde; `selected` lo resalta con el acento.
struct PodButtonStyle: ButtonStyle {
    var selected = false
    var height: CGFloat = 36
    var horizontalPadding: CGFloat = 14
    var fontSize: CGFloat = 13
    var quiet = false
    var expand = false

    func makeBody(configuration: Configuration) -> some View {
        PodButtonBody(style: self, configuration: configuration)
    }
}

private struct PodButtonBody: View {
    let style: PodButtonStyle
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        configuration.label
            .font(.system(size: style.fontSize, weight: style.selected ? .semibold : .regular))
            .lineLimit(1)
            .foregroundColor(style.quiet && !style.selected ? Theme.secondary : Theme.text)
            .padding(.horizontal, style.horizontalPadding)
            .frame(maxWidth: style.expand ? .infinity : nil)
            .frame(height: style.height)
            .background(shape.fill(fill))
            .overlay(shape.stroke(style.selected ? Theme.accent : Theme.border, lineWidth: 1))
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }

    private var fill: Color {
        if style.selected { return Theme.border }
        return style.quiet ? Color.clear : Theme.elevated
    }
}

/// Boton principal (acento).
struct AccentButtonStyle: ButtonStyle {
    var height: CGFloat = 32

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .foregroundColor(.white)
            .padding(.horizontal, 14)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.accent))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

struct SegmentItem<Value: Hashable>: Identifiable {
    let value: Value
    let label: String
    var id: Value { value }
}

/// Selector de segmentos (zoom, enfoque): el elegido va en claro.
struct Segmented<Value: Hashable>: View {
    let items: [SegmentItem<Value>]
    let selection: Value?
    var height: CGFloat = 28
    let onPick: (Value) -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items) { item in
                segment(item)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.elevated))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .opacity(isEnabled ? 1 : 0.4)
    }

    private func segment(_ item: SegmentItem<Value>) -> some View {
        let on = item.value == selection
        return Button {
            onPick(item.value)
        } label: {
            Text(item.label)
                .font(.system(size: 12, weight: on ? .semibold : .regular))
                .lineLimit(1)
                .foregroundColor(on ? Theme.background : Theme.secondary)
                .padding(.horizontal, 12)
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? Theme.text : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Deslizador con etiqueta y valor a la derecha; trabaja con enteros.
struct LabeledSlider: View {
    let label: String
    let valueText: String
    @Binding var value: Int
    let range: ClosedRange<Int>

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(valueText).foregroundColor(Theme.secondary).monospacedDigit()
            }
            Slider(value: doubleValue, in: Double(range.lowerBound)...Double(range.upperBound))
                .controlSize(.small)
                .tint(Theme.accent)
        }
    }

    private var doubleValue: Binding<Double> {
        Binding<Double>(
            get: { Double(value) },
            set: { newValue in
                let rounded = Int(newValue.rounded())
                if rounded != value { value = rounded }
            }
        )
    }
}

/// Fila con texto a la izquierda e interruptor a la derecha.
struct SwitchRow: View {
    let title: String
    var subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle).font(.system(size: 12)).foregroundColor(Theme.secondary)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Theme.accent)
        }
    }
}

/// Linea separadora de 1 px del color del borde.
struct Hairline: View {
    var body: some View {
        Rectangle().fill(Theme.border).frame(height: 1)
    }
}
