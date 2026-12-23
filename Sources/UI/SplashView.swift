import SwiftUI

struct SplashView: View {
    private let bgDark = Color(red: 0x0F / 255, green: 0x0F / 255, blue: 0x12 / 255)
    private let textPrimary = Color(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF7 / 255)
    private let textSecondary = Color(red: 0xA7 / 255, green: 0xA7 / 255, blue: 0xB3 / 255)
    private let accentCyan = Color(red: 0x25 / 255, green: 0xF4 / 255, blue: 0xEE / 255)
    private let accentPink = Color(red: 0xFE / 255, green: 0x2C / 255, blue: 0x55 / 255)

    var body: some View {
        ZStack {
            bgDark.ignoresSafeArea()

            VStack(spacing: 12) {
                Spacer()

                ZStack {
                    Text("TT Saver")
                        .font(.system(size: 32, weight: .bold))
                        .foregroundColor(accentCyan)
                        .offset(x: -1.5, y: -1)
                        .opacity(0.85)

                    Text("TT Saver")
                        .font(.system(size: 32, weight: .bold))
                        .foregroundColor(accentPink)
                        .offset(x: 1.5, y: 1)
                        .opacity(0.85)

                    Text("TT Saver")
                        .font(.system(size: 32, weight: .bold))
                        .foregroundColor(textPrimary)
                }

                HStack(spacing: 6) {
                    Capsule()
                        .fill(accentCyan)
                        .frame(width: 24, height: 3)
                    Capsule()
                        .fill(accentPink)
                        .frame(width: 24, height: 3)
                }

                Text("created by Sanman Newton Basson")
                    .font(.system(size: 13))
                    .foregroundColor(textSecondary)
                    .padding(.top, 4)

                Spacer()
            }
            .padding()
        }
    }
}
