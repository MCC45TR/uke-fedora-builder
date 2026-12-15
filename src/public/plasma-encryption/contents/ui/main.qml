// SPDX-License-Identifier: MIT
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasmasetup
import org.kde.plasmasetup.components as PlasmaSetupComponents
import org.uke.FirstSetup 1.0

PlasmaSetupComponents.SetupModule {
    id: page
    readonly property bool trLocale: Qt.locale().name.startsWith("tr")
    available: !AccountController.hasExistingUsers && enrollment.available
    nextEnabled: enrollment.pending || later.checked

    DiskEnrollment { id: enrollment }
    Connections {
        target: AccountController
        function onPasswordChanged() { page.resetChoice() }
        function onUsernameChanged() { page.resetChoice() }
    }

    function resetChoice(): void {
        enrollment.cancel()
        confirmation.clear()
        later.checked = false
    }

    contentItem: ColumnLayout {
        spacing: Kirigami.Units.largeSpacing
        Controls.Label {
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            text: page.trLocale
                ? "Şifreleme için her iki açılış yuvasında uyumlu çekirdek, en az %80 şarj ve harici güç gerekir. Kurulumdan sonra tablet yeniden başlar. İşlem bitene kadar kabloyu çıkarmayın."
                : "Encryption requires compatible kernels in both boot slots, at least 80% battery and external power. The tablet restarts after setup. Keep power connected until it finishes."
        }
        Controls.Label {
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            text: page.trLocale
                ? "Normal açılışta donanım anahtarı kullanılır. Kurtarma için ilk hesap parolanızı ayrı ve güvenli bir yerde saklayın. Parolanızı daha sonra değiştirmeniz kurtarma parolasını değiştirmez. Kilidi açık önyükleyicide başka bir sistem de donanım anahtarını isteyebilir."
                : "The hardware key unlocks the disk at startup. Keep your original account password separately for recovery, even if you change it later. With an unlocked bootloader, another OS on this tablet may also request the hardware key."
        }
        Kirigami.PasswordField {
            id: confirmation
            Layout.fillWidth: true
            visible: !enrollment.pending && !later.checked
            placeholderText: page.trLocale ? "Yeni hesap parolanızı doğrulayın (en az 12 karakter)" : "Confirm your new account password (12 characters minimum)"
            onTextChanged: error.visible = false
        }
        Controls.Button {
            visible: !later.checked
            enabled: enrollment.pending || confirmation.text.length >= 12
            text: enrollment.pending
                ? (page.trLocale ? "Şifreleme isteğini iptal et" : "Cancel encryption request")
                : (page.trLocale ? "Kurulum sonunda şifrele" : "Encrypt when setup finishes")
            onClicked: {
                if (enrollment.pending) {
                    page.resetChoice()
                    return
                }
                const accepted = confirmation.text === AccountController.password &&
                                 enrollment.request(confirmation.text)
                confirmation.clear()
                error.visible = !accepted
            }
        }
        Controls.Label {
            id: error
            Layout.fillWidth: true
            visible: false
            wrapMode: Text.WordWrap
            text: page.trLocale ? "Linux hâlâ şifresiz. Parolayı ve yukarıdaki şartları kontrol edin. İki yuva da uyumlu olduğunda Uke Control → Depolama bölümünden tekrar deneyebilirsiniz." : "Linux is still unencrypted. Check the password and the requirements above. You can retry in Uke Control → Storage once both slots are compatible."
        }
        Controls.Label {
            Layout.fillWidth: true
            visible: enrollment.pending
            wrapMode: Text.WordWrap
            text: page.trLocale ? "Beş dakika içinde kurulumu bitirin. Yeniden başlatılmazsa Uke Control → Depolama bölümünden durumu kontrol edin." : "Finish setup within five minutes. If the tablet does not restart, check Storage in Uke Control."
        }
        Controls.CheckBox {
            id: later
            visible: !enrollment.pending
            text: page.trLocale ? "Sonra yap, Linux şimdilik şifresiz kalsın" : "Set up later and leave Linux unencrypted for now"
            onCheckedChanged: confirmation.clear()
        }
    }
}
