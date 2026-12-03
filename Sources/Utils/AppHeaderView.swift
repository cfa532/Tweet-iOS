import SwiftUI

@available(iOS 16.0, *)
struct AppHeaderView: View {
    @State private var isLoginSheetPresented = false
    @State private var isSettingsSheetPresented = false
    @EnvironmentObject private var hproseInstance: HproseInstance
    @EnvironmentObject private var themeManager: ThemeManager
    
    var body: some View {
        HStack {
            // Left: User Avatar
            if hproseInstance.appUser.isGuest {
                Button(action: {
                    isLoginSheetPresented = true
                }) {
                    Avatar(user: hproseInstance.appUser, size: 36)
                }
            } else {
                NavigationLink(value: hproseInstance.appUser) {
                    Avatar(user: hproseInstance.appUser, size: 36)
                }
                .buttonStyle(PlainButtonStyle())
            }
            
            Spacer()
            
            // Middle: App Logo (tappable to scroll to top)
            Button(action: {
                NotificationCenter.default.post(name: .scrollToTop, object: nil)
            }) {
                Image("tweet_icon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 40, height: 40)
                    .clipShape(Circle())
            }
            .buttonStyle(PlainButtonStyle())
            
            Spacer()
            
            // Right: Settings Button
            Button(action: {
                isSettingsSheetPresented = true
            }) {
                Image(systemName: "gearshape.fill")
                    .resizable()
                    .frame(width: 24, height: 24)
                    .foregroundColor(XTheme.textColor)
            }
        }
        .padding(.horizontal)
        .background(XTheme.backgroundColor)
        .appSheet(isPresented: $isLoginSheetPresented) {
            LoginView()
                .environmentObject(hproseInstance)
        }
        .appSheet(isPresented: $isSettingsSheetPresented) {
            SettingsView()
                .environmentObject(hproseInstance)
                .environmentObject(themeManager)
        }
    }
    }
