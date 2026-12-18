// SPDX-License-Identifier: MIT
import QtQuick
import QtQuick.Controls as Controls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.plasmasetup
import org.kde.plasmasetup.components as PlasmaSetupComponents
import org.kde.plasmasetup.languageutil as Language
import org.uke.FirstSetup 1.0

PlasmaSetupComponents.SetupModule {
    id: page
    readonly property bool trLocale: Language.LanguageUtil.currentLanguage.startsWith("tr")
    readonly property bool passwordLongEnough: AccountController.password.length >= 12
    property bool requestFailed: false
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
        requestFailed = false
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
                ? "Normal açılışta donanım anahtarı kullanılır. Bu kurulumda oluşturduğunuz hesap parolası kurtarma parolası olarak kullanılır. Hesap parolanızı daha sonra değiştirmeniz kurtarma parolasını değiştirmez. Kilidi açık önyükleyicide başka bir sistem de donanım anahtarını isteyebilir."
                : "The hardware key unlocks the disk at startup. The account password you chose during setup is used for recovery. Changing your account password later leaves the recovery password as it was. With an unlocked bootloader, another OS on this tablet may also request the hardware key."
        }
        Controls.Label {
            Layout.fillWidth: true
            wrapMode: Text.WordWrap
            visible: !page.passwordLongEnough
            text: page.trLocale ? "Şifrelemek için geri dönüp en az 12 karakterli bir hesap parolası belirleyin." : "To enable encryption, go back and choose an account password with at least 12 characters."
        }
        Controls.Button {
            enabled: enrollment.pending || page.passwordLongEnough
            text: enrollment.pending
                ? (page.trLocale ? "Şifreleme isteğini iptal et" : "Cancel encryption request")
                : (page.trLocale ? "Kurulum sonunda şifrele" : "Encrypt when setup finishes")
            onClicked: {
                if (enrollment.pending) {
                    page.resetChoice()
                    return
                }
                later.checked = false
                page.requestFailed = !enrollment.request(AccountController.password)
            }
        }
        Controls.Label {
            Layout.fillWidth: true
            visible: page.requestFailed
            wrapMode: Text.WordWrap
            text: page.trLocale ? "Şifreleme isteği kabul edilmedi. Yukarıdaki koşulları sağlayıp tekrar deneyin veya kurulumu şimdilik şifresiz tamamlayın. Kurulumdan sonra Uke Control → Depolama bölümünden tekrar deneyebilirsiniz." : "Setup could not schedule encryption. Check the requirements and try again, or finish setup without encryption for now. You can retry in Uke Control → Storage after setup."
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
            onCheckedChanged: if (checked) page.requestFailed = false
        }
    }
}
