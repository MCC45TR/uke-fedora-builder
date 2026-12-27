// SPDX-License-Identifier: MIT
#include "grafit_health.hpp"
#include "grafit_install.hpp"
#include "grafit_light.hpp"
#include "grafit_sizes.hpp"
#include "grafit_fastboot.hpp"
#include "grafit_oem.hpp"

extern "C" int oem_size(uint64_t len) {
    return grafit::oem::byLength(len)!=nullptr;
}
extern "C" int oem_import(const char *release,size_t len) noexcept {
    try {
        uke::provision::File f("/run/uke-import.zip");
        const auto &pkg=grafit::oem::identify(f.fd);
        if(std::string_view(release,len)!=pkg.release)return 2;
        grafit::oem::stage(f.fd,"/var/lib/uke-oem-firmware",pkg);
        return 0;
    } catch(const std::exception &) {
        return 1;
    }
}
#include "i18n.hpp"
#include "panel.hpp"
#include "grafit_symbols.hpp"
#include "grafit_indicators.hpp"
#include <cassert>
#include <dirent.h>
#include <set>
#include <sstream>
#include <sys/inotify.h>
#include <sys/socket.h>

// Read the current state, including a key held before evdev was opened.
extern "C" int volume_up_held(int fd) {
    unsigned char keys[(KEY_MAX + 8) / 8]{};
    if (ioctl(fd, EVIOCGKEY(sizeof(keys)), keys) < 0)
        return -1;
    return (keys[KEY_VOLUMEUP / 8] >> (KEY_VOLUMEUP % 8)) & 1;
}

extern "C" int report_install() {
    if (geteuid() != 0)
        return 1;
    auto value = grafit::installation(getpid() != 1);
    printf("layout=%s\nverified=%d\nlun=%s\nroot=%s\ncapacity_bytes=%"
           "llu\nallocation_bytes=%"
           "llu\nlinux_bytes=%llu\npartitions=%zu\nboot_ab=%d\nrecovery_ab=%d\n",
           value.label(false).c_str(), int(value.verified), value.lun.c_str(), value.root.c_str(),
           (unsigned long long)value.capacity, (unsigned long long)value.pool,
           (unsigned long long)value.linuxBytes, value.partitions.size(), int(value.bootAB),
           int(value.recoveryAB));
    return value.valid ? 0 : 2;
}

struct Backend;
extern "C" bool recovery_capture(Backend*,const uint32_t*,size_t,size_t) __attribute__((weak));
extern "C" void recovery_metrics(uint64_t*) __attribute__((weak));
extern "C" void recovery_ram_info(uint64_t*) __attribute__((weak));
extern "C" int recovery_ram_apply(Backend*,unsigned,unsigned,unsigned) __attribute__((weak));
extern "C" int recovery_disk_panel(Backend*,const char*,bool,char*,size_t) __attribute__((weak));
struct RecoveryPrefs { int value[16]; char language[24]; };
static_assert(sizeof(RecoveryPrefs)==88);
extern "C" int recovery_preferences(Backend*,RecoveryPrefs*,bool) __attribute__((weak));
extern "C" int local_media(Backend*,int,const char*,size_t,char*,size_t) __attribute__((weak));
extern "C" {
int files(Backend *, int, const char *, const char *, char *, size_t);
const char *product_name();
const char *system_locale();
int status(Backend *, int);
int action(Backend *, int, const char *, const char *);
const char *admin(Backend *, size_t);
}
enum Page {
    Home,
    Usb,
    Auth,
    Disk,
    Reset,
    Confirm,
    Sharing,
    Notice,
    Terminal,
    Planner,
    Settings,
    LockedScreen,
    Health,
    KernelPage,
    IconPage,
    Diagnostics,
    Code,
    Manager,
    Backup,
    Details,
    Modes,
    FileConfirm,
    EditName,
    Transfer,
    Target,
    Chroot,
    RepairWarning,
    Network,
    WifiKey,
    NetConfirm,
    FsCheck,
    SectionMenu, Monitor, PartitionMap
};
enum Id {
    Back = 1,
    Language,
    Reserved,
    Lock,
    Connection,
    ResetMenu,
    Reboot = 8,
    A,
    B,
    Rescue,
    Mtp,
    Raw,
    KeepFiles,
    KeepSystem,
    User,
    Show,
    Unlock,
    Shift,
    Caps,
    Symbols,
    Layout,
    Space,
    Erase,
    Accept,
    Stop,
    Shell = 56,
    Decrypt = 57,
    FileAuth = 58,
    WriteMtp = 59,
    Jail = 60,
    Repair = 66,
    Online = 70,
    FirstKey = 100,
    CtrlKey = 170,
    AltKey,
    SeqKey,
    ChrootPage,
    ChrootStart,
    ToggleAuto,
    ToggleTorch,
    RepairReview,
    RepairStart,
    CpuFirst,
    CpuLast,
    RamStart,
    ToolFirst = 200,
    ScreenLock = 210,
    SlotMenu,
    KernelInfo,
    ToHome,
    DisplaySettings,
    Unsupported,
    CancelCopy,
    AboutIcon,
    SlotRefused,
    OpenLog,
    OpenExport,
    Brightness,
    LoginToggle,
    HiddenToggle,
    ReadToggle,
    AdbAfterLogin,
    UnlockSideload,
    ShowAdb,
    SettingsFirst = 250,
    ScaleFirst = 260,
    ThemeFirst = 270,
    TimeoutFirst = 275,
    PrivacyFirst = 280,
    LangFirst = 1140,
    KbFirst = 290,
    LogFirst = 295,
    LogTab = 300,
    HealthTab = 310,
    UsbTab = 320,
    KernelFirst = 325,
    BootFirst = 330,
    CodeFirst = 340,
    Reload = 350,
    LogPrev,
    LogNext,
    ExportNow,
    EntryFirst = 400,
    DetailFirst = 420,
    ModeFirst = 430,
    FileHome = 450,
    FileUsb,
    FileNew,
    FileEnter,
    FileParent,
    FilePrev,
    FileNext,
    FilePaste,
    SelectAll,
    FileTarget,
    FileApply,
    OpenNetwork = 500,
    OpenDnf,
    NetSave,
    NetCheck,
    NetUpgrade,
    NetReinstall,
    NetSsh,
    NetStop,
    NetRefresh,
    NetNext,
    NetPrev,
    NetApply,
    NetTab = 520,
    NetRow = 530,
    CopyToUsb = 950, OpenPlanner, OpenSsh, DeviceInfo, OpenDiagnostics, OpenFs,
    OpenKernelRestore, VaultUsb, VaultRemote, VaultSnapshots, VaultArchives, HealthStorage, HealthThermal
};
static_assert(sizeof(int) == 4);
static_assert(Reboot == 8 && Rescue == 11 && Mtp == 12 && Raw == 13 && KeepFiles == 14 &&
              KeepSystem == 15);
struct Button {
    int x, y, w, h, id;
    string put;
    bool hit(int u, int v) const { return u >= x && v >= y && u < x + w && v < y + h; }
};
struct UI {
    Panel &p;
    Backend *b;
    UI(Panel &screen, Backend *backend) : p(screen), b(backend) {}
    grafit::Installation installation;
    Page page = Home;
    bool touchPress = false;
    int usbState = -1;
    bool encrypted = false;
    int selection = 0, request = 0, user = 0, error = 0;
    bool media = false, tr = false, turkish = false, shift = false, caps = false, symbol = false,
         locked = false, dirty = true, touched = false;
    array<char, 257> pass{};
    array<char,257> firstSecret{};
    string firstName;
    bool enrolling() const { return request>=FirstUser && request<=FirstRepeat; }
    void clearEnrollment(){explicit_bzero(firstSecret.data(),firstSecret.size());firstName.clear();}
    size_t len = 0;
    Clock::time_point reveal{}, repeat{};
    vector<Button> buttons;
    int W = 0, H = 0, S = 0;
    int percentage = -1, slot = 0, used = 0, total = 0, wait = 0;
    const i18n::Locale *locale = i18n::find("en");
    bool setLocale(string_view code) {
        auto l = i18n::find(code);
        if (!l) return false;
        tr = l->code == "tr";
        locale = tr ? i18n::find("en") : l;
        languagePage = int(l-i18n::locales)/perPage;
        dirty = true;
        return true;
    }
    string_view localeCode() const { return tr ? "tr" : locale->code; }
    grafit::HealthLanguage healthLanguage() const {
        return {tr, [this](string_view id) { return t(id); }};
    }
    string_view t(string_view id) const {
        static constexpr auto turkishCatalog = i18n::find("tr");
        return (tr ? turkishCatalog : locale)->lookup(id);
    }
#include "grafit_terminal.hpp"
    int terminalFd = -1;
    bool ramLive = false;
    void closeRam(){
        if(!ramLive)return;
        if(b)action(b,109,nullptr,nullptr);
        ramLive=false;
        terminalFd=-1;
        termClear();
    }
    void showTerminal(){
        ramLive=request==Shell;
        terminalFd=status(b,ramLive?35:8);
        if(terminalFd<0){
            closeRam();
            notice(L("Terminal açılamadı.","Terminal unavailable."),Home);
            return;
        }
        go(Terminal);
    }
    void terminalRead(int fd){
        if(fd<0 || fd!=terminalFd || !consolePage(page))return;
        char chunk[4096];
        auto n=recv(fd,chunk,sizeof(chunk),MSG_DONTWAIT);
        if(n>0)output(string_view(chunk,n));
        else if(!n || (errno!=EAGAIN && errno!=EINTR))leave();
    }
    grafit::Lights lights;
    int nextSlot = 0, runningSlot = 0;
    bool slotReady = false;
    bool ctrl = false;
    void type(string_view text) {
        if (request==Shell && (text=="\033[5~"||text=="\033[6~")) {termAction(text=="\033[5~"?TermOlder:TermNewer);return;}
        termScroll=0;
        if (terminalFd >= 0 && send(terminalFd, text.data(), text.size(),
                                    MSG_NOSIGNAL | MSG_DONTWAIT) != ssize_t(text.size()))
            press(Back);
    }
    void wipe() {
        clearKeyPreview();
        explicit_bzero(pass.data(), pass.size());
        len = 0;
        reveal = {};
    }
    static bool consolePage(Page where) {
        return where == Terminal || where == Chroot || where == RepairWarning;
    }
    void go(Page next) {
        if(layer!=Layer::None)dropLayer();
        resetShade();quickOpen=false;unlockStart=entered=animationFrame={};
        toastUntil={};titleProgress=unlockProgress=1;
        if(next==Manager && page!=Manager && getpid()==1){
            entered=animationFrame=Clock::now();titleProgress=0;
        }
        if(next!=Auth){clearEnrollment();if(enrolling())request=0;}
        if(page==Monitor){memoryPending=0;memoryStatus.clear();}
        if(page==PartitionMap) clearDisk();
        keyboardCollapsed=false;
        dragControl=-1;resetScroll();
        cancelSlide();
        closeMenu();
        colorTest=-1;
        if(!reviewCommand.empty()){
            reviewCommand.clear();
            reviewText.clear();
            lastServiceResult="cancelled";
        }
        languageOpen = statusOpen = false;
        if (next == Home || next == LockedScreen || next == Usb) origin = -1;
        wipe();
        selection = 0;
        if (consolePage(page) && !consolePage(next)) {
            closeRam();
            termClear();
            terminalFd = -1;
        }
        page = next;
        focus = false;
        buttons.clear();
        ctrlLatch = altLatch = false;
        if (page == Home || page == LockedScreen)
            section = -1;
        dirty = true;
        shift = caps = symbol = false;
        repeat = {};
    }
    void erase() {
        if (page == Terminal) {
            type("\177");
            return;
        }
        if (len) {
            do {
                len--;
            } while (len && (pass[len] & 0xc0) == 0x80);
            explicit_bzero(pass.data() + len, pass.size() - len);
        }
        dirty = true;
    }
    void append(string_view s) {
        if (page == Terminal) {
            if (physicalAlt || altLatch)
                type("\033");
            if ((ctrl || ctrlLatch) && s.size() == 1 && s[0] >= '@' && s[0] < 127) {
                char v = s[0] & 31;
                type(string_view(&v, 1));
            } else
                type(s);
            ctrlLatch = altLatch = false;
            dirty = true;
            return;
        }
        if (page != Auth && page != EditName && page != WifiKey)
            return;
        if (len + s.size() < pass.size()) {
            memcpy(pass.data() + len, s.data(), s.size());
            len += s.size();
            dirty = true;
        }
    }
#include "grafit_files.hpp"
#include "grafit_frame.hpp"
#include "grafit_input.hpp"
#include "grafit_network.hpp"
#include "grafit_vault.hpp"
#include "grafit_wizard.hpp"
#include "grafit_care.hpp"
#include "grafit_wifi.hpp"
#include "grafit_plan.hpp"
#include "grafit_settings.hpp"
#include "grafit_tools.hpp"
#include "grafit_sections.hpp"
#include "grafit_control.hpp"
#include "grafit_monitor.hpp"
#include "grafit_partitions.hpp"

    bool authenticated() {
        return b && ((page == Planner && status(b, 13) == 1) || status(b, 12) == 1);
    }
    bool reconnectTried=false;
    bool sessionLive = false;
    void endSession() {
        adbLive=adbStarting=sharedUsb=false;
        netClear();
        slotReady = false;
        if (b)
            action(b, 53, nullptr, nullptr);
        sessionLive = false;
        forgetFiles();
        wipe();
        planReset();
    }
    bool guest() const {return b && status(b,21)==1;}
    bool serialLive = false, adbLive=false, adbAfterLogin=false, sideloadLogin=false;
    bool adbStarting=false, resumeWifi=false, sharedUsb=false;
    void releaseUdc(){
        if(serialLive && b)action(b,95,nullptr,nullptr);
        if((adbLive || adbStarting || sharedUsb) && b)action(b,111,nullptr,nullptr);
        serialLive=adbLive=adbStarting=sharedUsb=false;
        usbPending.clear();adbState.clear();
    }
    void startUsbAdb(bool reconnect=false){
        if(!b || !touchPress || guest())return;
        releaseUdc();
        request=80;
        if(netFd<0){
            error=action(b,reconnect?Online:110,nullptr,nullptr);
            if(!error){
                forgetFiles();sessionLive=false;netClear();
                netFd=status(b,8);offlineFiles=!reconnect;
                if(netFd<0){screenLock();return;}
                netBusy=-1;netTab=0;
            }
        }else error=0;
        if(!error && netBusy==-1)adbStarting=true;
        else if(!error)error=action(b,110,nullptr,nullptr);
        if(error){returnTo=Usb;go(Notice);return;}
        adbLive=true;
        go(Sharing);
    }
    void closeAdb(){
        releaseUdc();
        if(page==Sharing)go(Home);
        dirty=true;
    }
    void stopNetwork() {
        if(adbLive)closeAdb();
        if(login && b && !action(b,77,nullptr,nullptr)) {
            netClear();
            forgetFiles();
            sessionLive=true;
        } else endSession();
    }
    // A different mount or a detached disk requires exclusive ownership.
    // Never interrupt SSH, writes, downloads or a pending network request.
    bool exclusiveVolume(bool restore=true){
        if(netFd<0)return true;
        if(!b || jobRunning() || checkingFirmware() || netBusy || !remoteInfo.empty() || adbLive || ramLive){
            notice(L("Bölüm kullanımda. Etkin işlemleri Hizmetler’den inceleyin.",
                     "Volume busy. Review active tasks in Services."),Home);
            return false;
        }
        bool resume=restore && !offlineFiles && login;
        stopNetwork();
        action(b,50,nullptr,nullptr);
        resumeWifi=resume && sessionLive;
        return netFd<0;
    }
    void restoreWifi(){
        if(!resumeWifi || page!=Home || !b || jobRunning() || netFd>=0 || adbLive)return;
        resumeWifi=false;
        if(login && authenticated() && !action(b,Online,nullptr,nullptr)){
            sessionLive=false;forgetFiles();netClear();netFd=status(b,8);
            if(netFd>=0)netBusy=-1;else screenLock();
        }
    }
    string usbWaitFailed() const {
        return L("Bilgisayar yanıt vermedi. USB veri kablosunu kontrol edip yeniden deneyin.",
                 "No response from the computer. Check the USB data cable and try again.");
    }
    void checkSerial() {
        if(!serialLive || !b) return;
        bool waiting = status(b,28);
        if (!status(b,19)) {
            serialLive=false;
            if(page==Sharing && request==82) {
                if (waiting) notice(usbWaitFailed(),Usb);
                else go(Usb);
            }
            dirty=true;
        } else if (waiting && !status(b,28)) dirty=true;
    }
    void checkSharing() {
        if(adbStarting)return;
        if(b && adbLive){
            if(!status(b,6)){
                closeAdb();
                toast(L("ADB bağlantısı kapandı.","ADB disconnected."));
            }else if(page==Home && usbQuery(1).size()==64){
                request=80;go(Sharing);
            }
            return;
        }
        if (!b || page!=Sharing || serialLive) return;
        bool waiting = (request==80 || request==96) && status(b,28);
        if (status(b,6)) {
            if (waiting && !status(b,28)) dirty=true;
            return;
        }
        if(request==96 || sharedUsb){
            leave();
            if(waiting)toast(usbWaitFailed());
        }else if (waiting && login && !action(b,77,nullptr,nullptr)) {
            forgetFiles();
            sessionLive=true;
            notice(usbWaitFailed(),Usb);
        } else screenLock();
    }
    void leave() {
        if(ramLive){
            closeRam();
            go(Home);
            return;
        }
        if(adbLive && page==Sharing){go(Home);return;}
        if(sharedUsb && page==Sharing){releaseUdc();go(Usb);return;}
        if(page==Sharing && request==96){
            if(b)action(b,111,nullptr,nullptr);
            usbPending.clear();adbState.clear();
            usbTab=4;
            zipVerified=false;
            zipStatus.clear();
            go(Usb);
            return;
        }
        showingAuth = false;
        if (netFd >= 0 && (!jobRunning() || ((backgroundSafe() || serviceFiles) && page!=Transfer))) {
            if (page == WifiKey) wipe();
            go(Home);
            return;
        }
        if (serialLive && (page==Usb || (page==Sharing && request==82))) {
            go(Home);
            return;
        }
        if (netBusy >= 10)
            return;
        if (login && b && touchPress && (page == Sharing || page == Network || page == Terminal) &&
            !action(b, 77, nullptr, nullptr)) {
            netClear();
            sessionLive = true;
            forgetFiles();
            go(Home);
            return;
        }
        if (!login || (b && status(b, 13)) || !authenticated() || action(b, 73, nullptr, nullptr))
            endSession();
        else
            forgetFiles();
        go(login && !authenticated() ? LockedScreen : Home);
    }
    bool jobLocked = false, backlightOff = false;
    bool jobRunning() const {
        return fileQueue || serviceFiles || page == Transfer || fsState == 2 || netBusy == 5 || netBusy >= 10;
    }
    void sleepPanel(bool off) {
        if (off) { resetShade(); dragControl=-1; cancelSlide(); clearKeyPreview(); }
        if (off == backlightOff || getpid() != 1)
            return;
        auto path = string(grafit::health_detail::panel) + "bl_power";
        if (off && grafit::health_detail::readFile(path) != "0")
            return;
        int fd = grafit::light_detail::attribute(path);
        if (grafit::light_detail::set(fd, off ? "4" : "0")) {
            backlightOff = off;
            if (off) lights.automatic(false,false);
            lightCheck = {};
        } else if (off)
            grafit::light_detail::set(fd, "0");
        grafit::light_detail::drop(fd);
        dirty = true;
    }
    void screenLock() {
        closeRam();
        releaseUdc();resumeWifi=sideloadLogin=false;
        if(b && page==Sharing && request==96)action(b,111,nullptr,nullptr);
        resetShade();quickOpen=false;toastUntil={};unlockStart=entered=animationFrame={};
        clearKeyPreview();
        if(fileQueue&&paused)filePress(CancelCopy);
        if (serialLive && b) action(b,95,nullptr,nullptr);
        serialLive = false;
        languageOpen = statusOpen = false;
        if (jobRunning()) {
            lights.stop();
            jobLocked = true;
            dirty = true;
            repeat = {};
            return;
        }
        jobLocked = false;
        showingAuth = false;
        lights.stop();
        endSession();
        gesture = -1;
        go(LockedScreen);
    }
    void enter(Page target) {
        switch (target) {
        case PartitionMap: go(target);scanDrives(true);break;
        case Manager:
        case Backup:
            if (b && !(netFd>=0 && status(b,23)) && action(b, 72, nullptr, nullptr)) {
                notice(L("Dosya erişimi açılamadı.", "Cannot open file session."));
                return;
            }
            picked.clear();
            loadDir("home", target == Backup);
            break;
        case Diagnostics:
            loadLog();
            go(target);
            break;
        case Planner:
            planReset();
            openLayout();
            plan.screen = PMap;
            go(target);
            break;
        case Settings:
            if (settingsTab == 5 && b) {
                runningSlot = slot;
                nextSlot = 0;
                slotReady = false;
                grafit::refreshSlots(health, slot);
                slotReady = slot && access("/bin/uke-recovery-boot", X_OK) == 0;
            }
            go(target);
            if (showingAuth) {
                login = !login;
                showingAuth = false;
                preferences(true);
            }
            break;
        default:
            go(target);
            break;
        }
    }
    void begin(int op, Page next) {
        if(op==Shell && touchPress && b && !guest()){
            if(next==Chroot){go(Chroot);return;}
            if(next==Terminal && (netFd>=0 || adbLive || (login && authenticated()))){
                error=action(b,Shell,nullptr,nullptr);
                if(error){
                    notice(L("RAM kabuğu açılamadı. Oturumu ve boş belleği denetleyin.",
                             "Cannot start RAM shell. Check login and free memory."),Chroot);
                    return;
                }
                request=Shell;
                showTerminal();
                return;
            }
        }
        if (guest() && op!=Online && op!=Decrypt){
            notice(L("Bu işlem için kurulu bir Fedora yönetici hesabı gerekiyor.","This operation requires an installed Fedora administrator."),Home);
            return;
        }
        if(netFd>=0 && (serviceFiles|| (netBusy>=40 && netBusy<=59)) && op==FileAuth && (next==Manager||next==Backup)){
            notice(L("Dosyalar kullanılıyor.","File operation in progress."),Home);
            return;
        }
        if (netFd>=0 && op==FileAuth && (next==Manager || next==Backup || next==Diagnostics) &&
            b && status(b,23) && netBusy!=-1) {
            enter(next);
            return;
        }
        if(netFd>=0 && op==FileAuth && next==Settings && settingsTab!=5 && status(b,23)) {
            // The network worker already owns the authenticated session.
            enter(Settings);return;
        }
        if(netFd>=0 && next==Sharing && (op==Mtp||op==WriteMtp||op==81||op==83||op==84)){
            if(!b || !touchPress || serialLive || adbLive || netBusy==-1 || !status(b,23)){
                notice(L("USB bağlantısını ve oturumu denetleyin.","Check the USB connection and login."),Usb);
                return;
            }
            error=action(b,op,nullptr,nullptr);
            if(error){returnTo=Usb;go(Notice);return;}
            sharedUsb=true;request=op;go(Sharing);return;
        }
        if (netFd>=0 && op!=Online && !exclusiveVolume())return;
        if (op == FileAuth && authenticated()) {
            enter(next);
            return;
        }
        destination = next;
        request = op;
        user = 0;
        error = 0;
        info.clear();
        returnTo = Home;
        if (!touchPress) {
            error = 9;
            go(Notice);
            return;
        }
        if (b) {
            if (login && (op == Online || op == Repair || op == Jail || next == Sharing) &&
                authenticated()) {
                if (op == Online && netMedia)
                    action(b, 74, nullptr, nullptr);
                error = action(b, op, nullptr, nullptr);
                sessionLive = false;
                forgetFiles();
                if (error)
                    go(Notice);
                else if (op == Online)
                    netStart();
                else if (op == Repair || op == Jail)
                    showTerminal();
                else
                    go(Sharing);
                return;
            }
            if (op != Raw)
                error = action(b,
                               op == Online                  ? 71
                               : op == Repair                ? 65
                               : op == Mtp || op == WriteMtp ? 54
                                                             : 55,
                               nullptr, nullptr);
            if (error == 4)
                error = status(b, 15);
            sessionLive = false;
        }
        go(error ? Notice : Auth);
    }
    void wake(bool touch) {
        if (login && !guest()) {
            touchPress = touch;
            if (touch && b)
                action(b, 50, nullptr, nullptr);
            if(touch && b && status(b,33)==1 && !action(b,108,nullptr,nullptr)){
                sessionLive=true;
                touchPress=false;
                go(Home);
                return;
            }
            begin(FileAuth, Home);
            touchPress = false;
        } else
            go(Home);
    }
    void settingsOpen(int tab) {
        section = 7;
        settingsTab = tab;
        // Local controls never need a second mount. Slot changes still require
        // fresh authentication and exclusive access to the installation.
        if((netFd>=0 || adbLive) && tab!=5) {go(Settings);return;}
        if (tab == 5 || (tab == 6 && !guest()) || (b && getpid() == 1 && admin(b, 0)))
            begin(FileAuth, Settings);
        else
            go(Settings);
    }
    void back() {
        int parent = origin;
        backOne();
        if (parent >= 0 && page == Home) openSection(parent);
    }
    void backOne() {
        if (vaultBack() || (page == Network && netTab == 1 && wizardBack()) || careBack() ||
            wifiBack())
            return;
        switch (page) {
        case LockedScreen:
            break;
        case Transfer:
            filePress(CancelCopy);
            break;
        case NetConfirm:
        case WifiKey:
            error = 0;
            go(Network);
            break;
        case RepairWarning:
            go(Chroot);
            break;
        case Chroot:
            if (terminalFd >= 0)
                go(Terminal);
            else
                leave();
            break;
        case Planner:
            planBack();
            if (page == Home)
                leave();
            break;
        case Notice:
            if (returnTo == Home)
                leave();
            else
                go(returnTo);
            break;
        case Manager:
            if (folder.find('/') != string::npos)
                filePress(FileParent);
            else
                leave();
            break;
        case Details:
        case Target:
            go(page == Target ? Backup : Manager);
            break;
        case FileConfirm:
        case Modes:
        case EditName:
            go(Manager);
            break;
        case IconPage:
            go(Settings);
            break;
        case Code:
            if (qrBack == Home)
                leave();
            else
                go(qrBack);
            break;
        case Auth:
            if(request==OnlineUser){request=0;go(Network);break;}
            if(request==100){go(Usb);break;}
            if(request==98 && netFd>=0){go(Network);break;}
            [[fallthrough]];
        case Disk:
            showingAuth = false;
            leave();
            break;
        default:
            leave();
            break;
        }
    }
    void unlock() {
        if(page==Auth && enrolling()){
            if(!touchPress){dirty=true;return;}
            auto value=string_view(pass.data(),len);
            if(request==FirstUser){
                if(!validAccount(value)){error=1;dirty=true;return;}
                firstName.assign(value);request=FirstPass;
            }else if(request==FirstPass){
                if(len<12 || value.find(':')!=string_view::npos){error=1;dirty=true;return;}
                firstSecret=pass;request=FirstRepeat;
            }else{
                if(value!=string_view(firstSecret.data())){
                    explicit_bzero(firstSecret.data(),firstSecret.size());
                    request=FirstPass;wipe();error=2;dirty=true;return;
                }
                action(b,50,nullptr,nullptr);
                int result=action(b,107,firstName.c_str(),pass.data());
                clearEnrollment();request=0;wipe();
                if(result){
                    if(status(b,31)){request=FirstUser;go(Auth);error=3;}
                    else notice(L("Hesap kaydedilemedi. Disk durumunu denetleyin.","Could not save account. Check the disk."),Home);
                }else notice(L("Hesabı oluşturmak için Fedora’yı başlatın.","Start Fedora to create the account."),Home);
                return;
            }
            wipe();error=0;dirty=true;return;
        }
        if(page==Auth&&request==OnlineUser){
            if(!touchPress||!validAccount(string_view(pass.data(),len))||onlineStep!=3||!mobileInstall()){error=1;dirty=true;return;}
            onlineUser.assign(pass.data(),len);request=0;go(Network);return;
        }
        if (page == WifiKey) {
            if (netTab == 4)
                vaultSubmit();
            else if (netTab == 6)
                wifiSubmit();
            else
                netJoin();
            return;
        }
        if (page == Terminal) {
            type("\r");
            return;
        }
        if (page == EditName) {
            fileCommit();
            return;
        }
        if(page==Auth && request==100){
            if(!touchPress||!zipVerified||(olderZip&&!reviewedOlder)||string_view(pass.data(),len)!="ERASE USERDATA"){
                wipe();error=1;dirty=true;return;
            }
            if(!exclusiveVolume(false)){wipe();return;}
            if(serialLive)releaseUdc();
            error=action(b,100,nullptr,pass.data());
            wipe();
            if(error){notice(L("Kurulum engellendi. Oturum ve diski denetleyin.","Installation blocked. Check session and disk."),Usb);return;}
            zipCheck(true);
            return;
        }
        if(page==Auth && request==98 && guest()){
            if(!touchPress || len<12 || len>128){error=1;dirty=true;return;}
            netSend(19,{},true);
            if(netFd>=0) go(Network);
            return;
        }
        if (page != Auth || !b || wait)
            return;
        reveal = {};
        draw();
        if (request == Online && netMedia)
            action(b, 74, nullptr, nullptr);
        error = action(b, request, admin(b, user), pass.data());
        wipe();
        wait = status(b, 4);
        dirty = true;
        if (error == 1)
            return;
        if (error) {
            showingAuth = false;
            returnTo = Home;
            go(Notice);
            return;
        }
        if (request == Online) {
            netStart();
        } else if (request == Decrypt) {
            encrypted = false;
            installation = grafit::installation(false);
            go(Home);
        } else if (request == Shell || request == Jail || request == Repair) {
            showTerminal();
        } else if (request == FileAuth) {
            sessionLive = true;
            enter(destination);
            if(page==Home && login && touchPress && !serialLive && netFd<0 && b){
                if(adbAfterLogin && !sideloadLogin && !reconnectTried){
                    reconnectTried=true;
                    startUsbAdb(status(b,30)==1);return;
                }
            }
            if(page==Home && login && getpid()==1){
                unlockStart=animationFrame=Clock::now();unlockProgress=0;
            }
            // Only after the first successful local sign-in. Explicit Wi-Fi
            // off, lock/unlock and failed scans do not start a retry loop.
            if(destination==Home && login && !reconnectTried && !serialLive && netFd<0){
                reconnectTried=true;
                if(status(b,30)==1){
                    refreshHealth();
                    if(!action(b,Online,nullptr,nullptr)){
                        netClear();sessionLive=false;
                        netFd=status(b,8);
                        if(netFd>=0)netBusy=-1;
                        else screenLock();
                    }else if(!authenticated())screenLock();
                }
            }
            if(sideloadLogin && page==Home){go(Usb);usbTab=4;usbPress(737);}
        } else {
            if(request==82) serialLive=true;
            go(Sharing);
        }
    }
    void press(int id, string_view put = {}) {
        if (jobLocked)
            return;
        if(id==UnlockSideload){
            if(page==Auth && request==FileAuth && destination==Home && login && touchPress && !wait){
                sideloadLogin=true;unlock();sideloadLogin=false;
            }
            return;
        }
        if(adbLive && id==ShowAdb && page!=Auth && page!=Confirm && !jobRunning() && !ramLive){request=80;go(Sharing);return;}
        if(adbLive && id==Stop && page==Sharing && touchPress){closeAdb();return;}
        if(adbLive && page==Sharing && (id==Back || id==ToHome)){leave();return;}
        if(page==Confirm && request==ToolReview){
            if(id==ScreenLock){screenLock();return;}
            if(id==Back){bool local=checkReview;checkReview=false;go(local?Network:Home);return;}
            if(id!=Accept||!touchPress||Clock::now()<reviewAfter||reviewCommand.empty())return;
            string cmd=reviewCommand;
            bool local=checkReview;
            checkReview=false;
            go(local?Network:Home);
            auto result=toolBusy()?string("error: busy"):toolReply(cmd,true);
            if(!result.starts_with("queued"))lastServiceResult=result;
            if(local){
                if(result.starts_with("queued")&&shellOperation)checkOp=shellOperation;
                else checkReply(true,result);
            }else notice(result,Home);
            return;
        }
        if (id == ScreenLock && jobRunning()) {
            screenLock();
            return;
        }
        if(fileQueue && !statusOpen && (id==Back||id==ToHome) &&
           page==Manager && overlay==Overlay::None && (id==ToHome||folder.find('/')==string::npos)){
            go(Transfer);return;
        }
        if(fileQueue && (id==QueuePause||id==QueueBackground||id==QueueOpen)){
            filePress(id);dirty=true;return;
        }
        if(page==Manager && overlay!=Overlay::None && id==Back){closeMenu();return;}
        if (page == Home && languageOpen) {
            if (!languagePress(id)) languageOpen = false;
            dirty = true;
            return;
        }
        if(id==3170 && touchPress){ saveScreen();return; }
        if (page != LockedScreen && (statusOpen || id == StatusToggle)) {
            statusPress(id);
            return;
        }
        if ((netBusy>=10 && !backgroundSafe() && !ramLive) || fsState == 2)
            return;
        if ((serviceFiles || backgroundSafe()) &&
            (id==Reboot || id==Accept || id==637 || id==SlotMenu || id==Decrypt || id==ResetMenu || id==RepairStart || id==ChrootStart))
            return;
        dirty = true;
        if (page == LockedScreen)
            return;
        if (page == Transfer && id != CancelCopy && id != Back)
            return;
        if (id == DisplaySettings && page != Home && page != Settings)
            return;
        if(id==3171&&page==Network&&netTab==3&&!guest()&&remoteInfo.size()==5){transferInfo=!transferInfo;return;}
        if(monitorPress(id)||diskPress(id)||checkPress(id))return;
        if(id==3100 && (page==Terminal||page==EditName||page==WifiKey||page==Auth)){
            keyboardCollapsed=!keyboardCollapsed;
            return;
        }
        if(id==3101 && page==Settings){
            accentChoice=(accentChoice+1)%9;
            preferences(true);return;
        }
        if (termAction(id)) return;
        if (page == Settings && settingsTab == 3 && languagePress(id))
            return;
        if (page == Planner && planPress(id))
            return;
        if (sectionPress(id)) return;
        if (id >= ToolFirst && id < ToolFirst + 8) {
            section = id - ToolFirst;
            switch (section) {
            case 0:
                begin(FileAuth, Manager);
                break;
            case 1:
                usbTab = 0;
                go(Usb);
                break;
            case 2:
            case 5:
            case 6:
            case 7:
                openSection(section);
                break;
            case 3:
                healthTab = 0;
                go(Health);
                break;
            case 4:
                logTab = 0;
                previousBoot = false;
                begin(FileAuth, Diagnostics);
                break;

            }
            return;
        }
        if (id >= SettingsFirst && id < SettingsFirst + 8) {
            settingsOpen(id - SettingsFirst);
            return;
        }
        if (id >= LogTab && id < LogTab + 6) {
            logTab = id - LogTab;
            logOffset = 0;
            return;
        }
        if (id >= HealthTab && id < HealthTab + 5) {
            healthTab = id - HealthTab;
            return;
        }
        if (id >= UsbTab && id < UsbTab + 3) {
            usbTab = id - UsbTab;
            return;
        }
        if (id >= CodeFirst && id < CodeFirst + 5) {
            showQR(id - CodeFirst, page);
            return;
        }
        if (id==733 && page==Network && netTab==3 && touchPress && !netBusy && remoteInfo.empty()) {
            if(guest()){request=98;error=0;go(Auth);return;}
            netChoice=19;
            go(NetConfirm);
            return;
        }
        if(id>=1060&&id<1066&&page==Settings&&settingsTab==1){
            screenSeconds=timeouts[id-1060];dirty=true;preferences(true);return;
        }
        if(id>=1050 && id<=1054 && touchPress && page==Settings && settingsTab==0){
            locked=id!=1050;
            pendingRotation=locked?id-1051:-1;
            if(b)action(b,51,nullptr,nullptr);
            dirty=true; preferences(true); return;
        }
        if (id>=730 && id<=732 && page==Network && netTab==3 && !netBusy && touchPress && serialLive && sshPair.starts_with("SHA256:")) {
            auto key=usbQuery(id==730 ? 11 : 10,sshPair);
            sshPair.clear();
            if(id!=730 && key.starts_with("ssh-ed25519 ")) netSend(id==731?17:18,key);
            return;
        }
        if (id==637 && !serviceFiles && page==Network && touchPress && !netBusy) {
            if(adbLive){
                if(!offlineFiles)netSend(71);
                go(Usb);return;
            }
            stopNetwork();
            go(Usb);
            return;
        }
        if (id == OpenNetwork || id == OpenDnf) {
            netOpen(id == OpenNetwork ? 0 : 2);
            return;
        }
        if (id >= NetSave && id <= NetRow + 3) {
            netAction(id);
            return;
        }
        if (usbPress(id))
            return;
        if (id == 548) {
            netOpen(4);
            return;
        }
        if (id == 549) {
            netOpen(1);
            return;
        }
        if (id == 550) {
            netOpen(5);
            return;
        }
        if (page == Network && netTab == 1 && id >= 560 && id <= 599) {
            wizardAction(id);
            return;
        }
        if (id >= 750 && id <= 799) {
            vaultAction(id);
            return;
        }
        if (id >= 640 && id < 680) {
            wifiAction(id);
            return;
        }
        if (id >= 680 && id < 710) {
            careAction(id);
            return;
        }
        if (id >= EntryFirst || id == CancelCopy) {
            filePress(id);
            return;
        }
        if (id >= ScaleFirst && id < ScaleFirst + 7)
            scale = id - ScaleFirst + 6;
        else if (id >= TimeoutFirst && id < TimeoutFirst + 5)
            idle = array{0, 30, 60, 120, 300}[id - TimeoutFirst];
        else if (id >= PrivacyFirst && id < PrivacyFirst + 3)
            privateIdle = array{60, 90, 180}[id - PrivacyFirst];
        else if (id >= LogFirst && id < LogFirst + 4)
            recordMask ^= 1 << (id - LogFirst);
        else
            switch (id) {
            case Stop:
                if(page==Sharing && request==82 && serialLive) {
                    if(!touchPress) return;
                    if(b) action(b,95,nullptr,nullptr);
                    serialLive=false;
                    go(Usb);
                    return;
                }
                back();
                return;
            case Back:
                back();
                return;
            case ToHome:
                leave();
                return;
            case ScreenLock:
                screenLock();
                return;
            case Language:
                if (page == Home) {
                    languageOpen = true;
                    return;
                }
                if (page == Settings) {
                    settingsTab = 3;
                    return;
                }
                setLocale(localeCode() == "en" ? "tr" : "en");
                refreshHealth();
                if (page == Diagnostics) {
                    loadLog();
                }
                break;
            case KbFirst:
            case KbFirst + 1:
                turkish = id == KbFirst;
                break;
            case Lock:
                locked = !locked;
                if (b)
                    action(b, 51, nullptr, nullptr);
                break;
            case ThemeFirst:
            case ThemeFirst + 1:
                light = id == ThemeFirst + 1;
                break;
            case DisplaySettings:
                settingsOpen(0);
                return;
            case ToggleAuto:
                autoBrightness(!followLight);
                preferences(true);
                return;
            case CpuFirst:
            case CpuLast:
                if (b) {
                    error = touchPress ? action(b, 85 + id - CpuFirst, nullptr, nullptr) : 9;
                    if (error) {
                        returnTo = Settings;
                        go(Notice);
                    }
                }
                return;
            case ToggleTorch:
                if (b && !lights.torch(!lights.torch(), false))
                    notice(L("Fener güvenle etkinleştirilemedi.", "Flashlight unavailable."),
                           Settings);
                return;
            case Brightness:
                if (tapX >= 0)
                    for (auto btn : buttons)
                        if (btn.id == id) {
                            int v = clamp((tapX - btn.x) * 100 / btn.w, 5, 100);
                            if (brightness(v))
                                preferences(true);
                            else
                                notice(L("Parlaklık denetimine erişilemiyor.",
                                         "Brightness control unavailable."),
                                       Settings);
                            return;
                        }
                return;
            case HiddenToggle:
                hidden = !hidden;
                break;
            case ReadToggle:
                readOnly = !readOnly;
                break;
            case AdbAfterLogin:
                if(!touchPress || page!=Settings || settingsTab!=2)return;
                if(adbLive){closeAdb();go(Settings);}
                if(!login || (!authenticated() && !(netFd>=0 && b && status(b,23)))){toast(L("Önce yerel giriş yapın.","Sign in locally first."));return;}
                adbAfterLogin=!adbAfterLogin;
                preferences(true);
                if(preferenceError)toast(L("Ayar kaydedilemedi.","Could not save settings."));
                return;
            case LoginToggle:
                showingAuth = true;
                begin(FileAuth, Settings);
                if (page == Notice)
                    showingAuth = false;
                return;
            case SlotMenu:
                settingsOpen(5);
                return;
            case KernelInfo:
                devChannel = health.channel != "Stable";
                go(KernelPage);
                return;
            case KernelFirst:
            case KernelFirst + 1:
                devChannel = id == KernelFirst;
                return;
            case SlotRefused:
                showQR(4, Settings);
                return;
            case AboutIcon:
                go(IconPage);
                return;
            case Unsupported:
                notice(L("Bu denetim için etkin masaüstü oturumu gerekiyor.",
                         "This control requires an active desktop session."),
                       Settings);
                return;
            case OpenLog:
            case OpenExport:
                section = 4;
                logTab = id == OpenLog ? 2 : 4;
                begin(FileAuth, Diagnostics);
                return;
            case BootFirst:
            case BootFirst + 1:
                previousBoot = id != BootFirst;
                logOffset = 0;
                return;
            case Reload:
                refreshHealth();
                if (page == Diagnostics)
                    loadLog();
                return;
            case ExportNow:
                exportLog();
                return;
            case LogPrev:
                logOffset = max(0, logOffset - 1);
                return;
            case LogNext:
                logOffset++;
                return;
            case Shell:
                section = 5;
                begin(Shell, Chroot);
                return;
            case ChrootPage:
                go(Chroot);
                return;
            case RepairReview:
                if (page == Chroot && touchPress)
                    go(RepairWarning);
                return;
            case RepairStart:
            case ChrootStart:
            case RamStart:
                if (page != (id == RepairStart ? RepairWarning : Chroot) || !touchPress)
                    return;
                if(terminalFd>=0){go(Terminal);return;}
                if(id==RamStart){
                    if(b)action(b,50,nullptr,nullptr);
                    begin(Shell,Terminal);
                    return;
                }
                if(!exclusiveVolume())return;
                if (!login || !authenticated())
                    endSession();
                if (b)
                    action(b, 50, nullptr, nullptr);
                begin(id == RepairStart ? Repair : Jail, Terminal);
                return;
            case ResetMenu:
                begin(FileAuth, Reset);
                return;
            case Decrypt: {
                request = id;
                error = 0;
                go(Auth);
            }
                return;
            case Mtp:
                begin(!readOnly ? WriteMtp : Mtp, Sharing);
                return;
            case Raw:
                request = id;
                go(Disk);
                return;
            case Reboot:
                request = id;
                go(Confirm);
                return;
            case A:
            case B:
                if (!slotReady || !touchPress)
                    return;
                [[fallthrough]];
            case Rescue:
            case KeepFiles:
            case KeepSystem:
                if (authenticated()) {
                    request = id;
                    go(Confirm);
                }
                return;
            case User:
                user = b && admin(b, user + 1) ? user + 1 : 0;
                wipe();
                return;
            case Show:
                reveal = Clock::now() < reveal ? Clock::time_point{} : Clock::now() + seconds(3);
                return;
            case Unlock:
                unlock();
                return;
            case Accept:
                if (page == Disk && touchPress) {
                    if (b)
                        action(b, 52, nullptr, nullptr);
                    begin(Raw, Sharing);
                } else if (page == Confirm && b &&
                           (request == Reboot || (touchPress && authenticated()))) {
                    if(request==Reboot)restarting();
                    endSession();
                    error = action(b, request, nullptr, nullptr);
                    returnTo = Home;
                    go(Notice);
                }
                return;
            case CtrlKey:
                ctrlLatch = !ctrlLatch;
                return;
            case AltKey:
                altLatch = !altLatch;
                return;
            case SeqKey:
                type(put);
                return;
            case Shift:
                shift = !shift;
                return;
            case Caps:
                caps = !caps;
                return;
            case Symbols:
                symbol = !symbol;
                shift = false;
                return;
            case Layout:
                turkish = !turkish;
                return;
            case Space:
                append(" ");
                return;
            case Erase:
                erase();
                return;
            default:
                if (id >= FirstKey && id < CtrlKey) {
                    append(put);
                    shift = false;
                }
                return;
            }
        preferences(true);
    }
    void restarting(){
        buttons.clear();wipe();lights.stop();
        fill(p.pixels.begin(),p.pixels.end(),bg);
        label({left,H*4/10,W-2*left,H/10},L("Yeniden başlatılıyor…","Restarting…"),32,fg,1);
        label({left,H*5/10,W-2*left,H/12},L("Oturumlar kapatılıyor ve disk eşitleniyor.","Closing sessions and syncing storage."),19,muted,1);
        p.rounded({W/4,H*64/100,W/2,u(8)},u(4),rule);
        p.flush();
        for(int i=1;i<=8;i++){
            p.rounded({W/4,H*64/100,W*i/24,u(8)},u(4),mint);
            p.flush(H*64/100,H*64/100+u(8));
            usleep(16000);
        }
    }
    void draw() {
        if (!entryPage() || !keyboardVisible() || jobLocked || statusOpen) clearKeyPreview();
        dirty = false;
        if(layer!=Layer::None && presentLayer(false))return;
        buttons.clear();
        W = p.logicalW;
        H = p.logicalH;
        vertical = H > W;
        left = W * 39 / 1000;
        bar = min(H / 10, u(83));
        bottom = H - min(H / 9, u(90));
        S = u(21);
        theme();
        fill(p.pixels.begin(), p.pixels.end(), bg);
        if(colorTest>=0 && page==Home && !jobLocked){
            static constexpr Color patterns[]={0xff0000,0x00ff00,0x0000ff,0xffffff,0x000000};
            fill(p.pixels.begin(),p.pixels.end(),patterns[colorTest]);
            buttons.clear();
            return;
        }
        if (page == Sharing && !jobLocked && (request == 80 || request == 81 || request==96))
            adbState = usbQuery(1);
        else
            adbState.clear();
        if (page == LockedScreen || jobLocked)
            lockFace(wantedLayer()==Layer::Lock);
        else if (page == Home && languageOpen) {
            heading(L("Dil", "Language"));
            languageGrid(content());
            chip({left,bottom,W-2*left,H-bottom},Back,L("Kapat", "Close"));
        }
        else if (statusOpen && !(shadeClosing && shadePull)){
            if(quickOpen)quickDraw();
            else statusDraw();
        }
        else {
            banner();
            switch (page) {
            case Monitor:monitorDraw();break;
            case PartitionMap:diskDraw();break;
            case SectionMenu:
                sectionDraw();
                break;
            case Home:
                home();
                break;
            case Planner:
                planDraw();
                break;
            case Settings:
                settings();
                break;
            case Manager:
            case Backup:
                fileDraw();
                break;
            case Details:
            case FileConfirm:
            case Modes:
            case Target:
                detailsDraw();
                break;
            case Transfer:
                progressDraw();
                break;
            case Diagnostics:
                diagnosticDraw();
                break;
            case Code:
                codeDraw();
                break;
            case FsCheck:
                fsDraw();
                break;
            case Health:
                healthDraw();
                break;
            case KernelPage:
                kernels();
                break;
            case Network:
            case NetConfirm:
                netDraw();
                break;
            case WifiKey:
                if (netTab == 4)
                    vaultInput();
                else if (netTab == 6)
                    wifiInput();
                else
                    inputDraw();
                break;
            case Terminal:
            case Auth:
            case EditName:
            case Chroot:
            case RepairWarning:
                inputDraw();
                break;
            default:
                legacyDraw();
                break;
            }
            foot();
            keyboardPopup();
            menuDraw();
        }
        if(presentLayer(true))return;
        composeMotion();
        if(toastUntil!=Clock::time_point{} && page!=LockedScreen && !jobLocked){
            Rect box{left,bottom-u(70),W-left*2,u(58)};
            panel(box,blue);label(box,toastText,19,ink,1);
        }
        p.flush();
    }
};

struct Device {
    int fd = -1;
    input_absinfo ax{}, ay{};
    int slot = 0, x = -1, y = -1;
    bool digitizer = false, externalPen = false, inRange = false;
    bool keyboard = false, mouse = false, mt = false, down = false, was = false, dropped = false;
    int pendingX=-1, pendingY=-1;
    void motion(UI &ui) {
        if(pendingX<0)return;
        int u=pendingX,v=pendingY;
        pendingX=pendingY=-1;
        if(ui.shadeStart>=0)ui.slideShade(v,u);
        else if(ui.page==LockedScreen)ui.slideTo(v);
        else {ui.moveControl(u,false);ui.fileMotion(u,v);ui.termMotion(u,v);}
    }
    // Only completed contact reports may move the pointer. Keep the last
    // position between edges, even if the read ends partway through a report.
    bool report(UI &ui, const Panel &p) {
        if(!mt || x<0 || y<0)return false;
        auto scale=[](int value,const input_absinfo &a,int n){
            return int((int64_t(clamp(value,a.minimum,a.maximum))-a.minimum)*(n-1)/
                       (int64_t(a.maximum)-a.minimum));
        };
        auto [u,v]=p.logical(scale(x,ax,p.w),scale(y,ay,p.h));
        if(down!=was){
            motion(ui);
            ui.tap(u,v,down,true);
            was=down;
            return true;
        }
        if(!down || !(ui.heldId>=0 || ui.dragControl>=0 || ui.scrolling ||
                       ui.termDragging || ui.gesture>=0 || ui.shadeStart>=0))return false;
        pendingX=u;pendingY=v;
        return true;
    }
};
static void discover(vector<Device> &devs) {
    for (int i = 0; i < 64; i++) {
        string name = "/dev/input/event" + to_string(i);
        auto &d = devs[i];
        if (d.fd >= 0)
            continue;
        d = Device{};
        d.fd = open(name.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK);
        if (d.fd < 0)
            continue;
        // Own the power key only while the foreground DRM client is alive.
        unsigned char keys[KEY_MAX / 8 + 1] = {};
        if (ioctl(d.fd, EVIOCGBIT(EV_KEY, sizeof(keys)), keys) >= 0 &&
            (keys[KEY_POWER / 8] & (1 << (KEY_POWER % 8))) &&
            !(keys[KEY_A / 8] & (1 << (KEY_A % 8))))
            if (ioctl(d.fd, EVIOCGRAB, 1) < 0) {
                close(d.fd);
                d.fd = -1;
                continue;
            }
        auto has = [&](int k) { return (keys[k / 8] >> (k % 8)) & 1; };
        d.digitizer = has(BTN_TOOL_PEN) || has(BTN_TOOL_RUBBER) || has(BTN_STYLUS);
        if (d.digitizer) {
            input_id id{};
            d.externalPen = ioctl(d.fd, EVIOCGID, &id) == 0 &&
                            (id.bustype == BUS_USB || id.bustype == BUS_BLUETOOTH);
            unsigned char current[KEY_MAX / 8 + 1]{};
            auto held = [&](int code) { return (current[code / 8] >> (code % 8)) & 1; };
            if (ioctl(d.fd, EVIOCGKEY(sizeof current), current) >= 0)
                d.inRange = held(BTN_TOOL_PEN) || held(BTN_TOOL_RUBBER);
        }
        d.keyboard = has(KEY_A) && has(KEY_ENTER) && has(KEY_SPACE);
        unsigned char rel[REL_MAX / 8 + 1] = {};
        d.mouse = has(BTN_LEFT) && ioctl(d.fd, EVIOCGBIT(EV_REL, sizeof rel), rel) >= 0 &&
                  (rel[0] & 3) == 3;
        char label[128] = {};
        ioctl(d.fd, EVIOCGNAME(sizeof(label) - 1), label);
        d.mt = (string_view(label) == "POCO Pad X1 Touchscreen" ||
                string_view(label) == "Xiaomi Pad 7 Touchscreen") &&
               ioctl(d.fd, EVIOCGABS(ABS_MT_POSITION_X), &d.ax) == 0 &&
               ioctl(d.fd, EVIOCGABS(ABS_MT_POSITION_Y), &d.ay) == 0 &&
               d.ax.maximum > d.ax.minimum && d.ay.maximum > d.ay.minimum;
    }
}
static int run(UI &ui) {
    auto &p = ui.p;
    vector<Device> devs(64);
    int notify = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    if (notify >= 0)
        inotify_add_watch(notify, "/dev/input", IN_CREATE | IN_DELETE);
    discover(devs);
    int mx = p.w / 2, my = p.h / 2;
    ui.preferences(false);
    ui.installation = grafit::installation(false);
    if (ui.guest() || !admin(ui.b,0)) ui.login=false;
    if (ui.login) ui.screenLock();
    else if(status(ui.b,31)){ ui.request=UI::FirstUser;ui.go(Auth); }
    int oldY = -1;
    auto jobTick = Clock::now();
    auto tick = Clock::now(), refresh = tick;
    auto activity = tick;
    int minute = -1;
    bool interacted = false;
    Page previous = Home;
    bool wasLocked = false;
    for (;;) {
        auto now = Clock::now();
        ui.checkLight(now);
        if(ui.powerDue!=Clock::time_point{} && now>=ui.powerDue)ui.powerAction();
        if(ui.toastUntil!=Clock::time_point{} && now>=ui.toastUntil){ui.toastUntil={};ui.dirty=true;}
        if (ui.lights.update()) {
            if (!ui.lights.automatic()) ui.lightCheck = now + seconds(3);
            ui.refreshHealth();
            ui.dirty = true;
        }
        bool cursor =
            any_of(devs.begin(), devs.end(), [](auto &d) { return d.fd >= 0 && d.mouse; });
        bool keys =
            any_of(devs.begin(), devs.end(), [](auto &d) { return d.fd >= 0 && d.keyboard; });
        bool stylus = any_of(devs.begin(), devs.end(), [](const auto &d) {
            return d.fd >= 0 && d.digitizer && (d.externalPen || d.inRange);
        });
        if (ui.mouse != cursor || ui.hardwareKeyboard != keys || ui.pen != stylus) {
            ui.pen = stylus;
            ui.mouse = cursor;
            ui.hardwareKeyboard = keys;
            ui.dirty = true;
            ui.ctrl = ui.physicalShift = ui.physicalAlt = false;
        }
        if (previous != ui.page || interacted) {
            if (previous != ui.page)
                refresh = now;
            previous = ui.page;
            activity = now;
            interacted = false;
        }
        int limit = ui.serialLive || ui.adbLive || (ui.netFd >= 0 && (ui.page == Home || ui.page == Usb || ui.page == Network)) ? 540
                    : ui.page == Home && !ui.sessionLive ? ui.idle
                    : ui.page == Sharing               ? 540
                                                       : ui.privateIdle;
        if (ui.jobLocked && !ui.jobRunning())
            ui.screenLock();
        if (!ui.jobLocked && ui.jobRunning() && limit && now >= activity + seconds(limit))
            ui.screenLock();
        if (ui.page == LockedScreen) {
            int m = int(time(nullptr) / 60);
            if (minute != m) {
                minute = m;
                ui.dirty = true;
            }
        } else if (ui.page == Network && (ui.netBusy == 5 || ui.netBusy >= 10)) {
            // Continue an explicitly requested download, like a local transfer.
        } else if (ui.page == Transfer || ui.fileQueue) {
            if (now >= jobTick) {
                ui.progress();
                jobTick = now + milliseconds(500);
            }
        } else if (!ui.jobLocked && limit && now >= activity + seconds(limit))
            ui.screenLock();
        if (ui.screenSeconds && !ui.backlightOff && now >= activity+seconds(ui.screenSeconds))
            ui.sleepPanel(true);
        if (ui.fsState == 2 && now >= jobTick) {
            ui.fsState = status(ui.b, 14);
            ui.dirty = true;
            jobTick = now + milliseconds(500);
        }
        ui.monitorTick();
        if (now >= refresh) {
            ui.pollCopy();
            if(ui.serialLive) ui.checkSerial();
            if (ui.page == Usb || ui.page == Sharing || (ui.jobLocked && !ui.backlightOff))
                ui.dirty = true;

            auto update = [&](int &field, int i) {
                int v = status(ui.b, i);
                if (field != v) {
                    field = v;
                    ui.dirty = true;
                }
            };
            update(ui.percentage, 0);
            if(ui.netFd>=0 && ui.netBusy==0 && !ui.serviceFiles)status(ui.b,34);
            update(ui.slot, 1);
            update(ui.used, 2);
            update(ui.total, 3);
            update(ui.wait, 4);
            {
                bool enc = status(ui.b, 11);
                if (enc != ui.encrypted) {
                    ui.encrypted = enc;
                    ui.dirty = true;
                }
            }
            ui.refreshHealth();
            if (ui.sessionLive && !ui.authenticated())
                ui.screenLock();
            if (ui.page == Reset) {
                bool found = status(ui.b, 7);
                if (found != ui.media) {
                    ui.media = found;
                    ui.dirty = true;
                }
            }
            ui.restoreWifi();
            ui.checkSharing();
            refresh = now + seconds(ui.page == Sharing || ui.wait ? 1 : 5);
        }
        bool suspendRotation = ui.locked || ui.backlightOff || ui.jobLocked ||
                               ui.page == LockedScreen || !status(ui.b,32);
        if (wasLocked != suspendRotation) {
            wasLocked = suspendRotation;
            action(ui.b,51,nullptr,nullptr);
            tick = suspendRotation ? Clock::time_point::max() : now;
        }
        if (now >= tick || ui.pendingRotation>=0) {
            bool touching = any_of(devs.begin(),devs.end(),[](auto &d){ return d.down; });
            int r = ui.pendingRotation>=0 ? ui.pendingRotation :
                    suspendRotation || touching ? -1 : status(ui.b,5);
            ui.pendingRotation=-1;
            if (r >= 0 && r != p.rot) {
                ui.clearKeyPreview();
                p.rotate(r);
                mx = p.logicalW / 2;
                my = p.logicalH / 2;
                ui.cancelSlide();
                ui.dirty = true;
            }
            tick = suspendRotation ? Clock::time_point::max() : now + milliseconds(r == -2 ? 3000 : 300);
        }
        if (ui.reveal != Clock::time_point{} && now >= ui.reveal) {
            ui.reveal = {};
            ui.dirty = true;
        }
        if (ui.repeat != Clock::time_point{} && now >= ui.repeat) {
            ui.erase();
            ui.repeat = now + milliseconds(80);
        }
        if (ui.previewKey.id >= 0 && now >= ui.previewKey.expiry) ui.clearKeyPreview();
        ui.scrollTick(now);
        ui.fileHeld(now);
        ui.slideFrame(now);
        ui.motionTick(now);
        if (ui.dirty && !ui.backlightOff) {
            ui.draw();
            oldY = -1;
        }
        if (cursor && oldY < 0) {
            int x = mx, y = my;
            int h = ui.u(28);
            // Overlay the pointer on scanout only. The logical canvas stays clean.
            for (int j = 0; j < h && y + j < p.logicalH; j++)
                for (int i = 0; i <= j * 2 / 3 && x + i < p.logicalW; i++) {
                    int xx = x + i, yy = y + j;
                    int dx = p.rot == 1   ? p.w - 1 - yy
                             : p.rot == 2 ? p.w - 1 - xx
                             : p.rot == 3 ? yy
                                          : xx;
                    int dy = p.rot == 1   ? xx
                             : p.rot == 2 ? p.h - 1 - yy
                             : p.rot == 3 ? p.h - 1 - xx
                                          : yy;
                    if (p.scan)
                        p.scan[dy * p.stride + dx] =
                            (i < 2 || i + 2 > j * 2 / 3 || j >= h - 2) ? 0 : 0xffffff;
                }
            oldY = y;
        }
        array<pollfd, 74> fds{};
        fds[71]={status(ui.b,36),POLLPRI,0};
        fds[72]={status(ui.b,37),POLLIN,0};
        fds[70]={ui.terminalFd,POLLIN,0};
        fds[69]={status(ui.b,24),POLLIN,0};
        fds[67] = {status(ui.b,17), POLLPRI, 0};
        fds[68] = {status(ui.b,18), POLLIN, 0};
        for (size_t i = 0; i < devs.size(); i++)
            fds[i] = {devs[i].fd, POLLIN, 0};
        fds[64] = {ui.netFd>=0 ? ui.netFd : ui.terminalFd>=0 && !ui.ramLive ? -1 : status(ui.b,8),
                   short(ui.netFd>=0 ? POLLIN : POLLPRI), 0};
        fds[65] = {ui.locked ? -1 : status(ui.b, 9), POLLIN, 0};
        fds[66] = {ui.lights.fd(), POLLIN, 0};
        fds.back() = {notify, POLLIN, 0};
        auto due = min(min(refresh, tick), ui.lights.deadline());
        if(ui.animationFrame!=Clock::time_point{})due=min(due,ui.animationFrame);
        if (ui.lightCheck != Clock::time_point{}) due = min(due,ui.lightCheck);
        if (status(ui.b,28)) {
            refresh = min(refresh, now + milliseconds(250));
            due = min(due,refresh);
        }
        if (ui.page == Transfer || ui.fileQueue || ui.fsState == 2)
            due = min(due, jobTick);
        else if (ui.page != LockedScreen && limit && !ui.jobLocked)
            due = min(due, activity + seconds(limit));
        if(ui.screenSeconds && !ui.backlightOff && activity+seconds(ui.screenSeconds)>now)
            due=min(due,activity+seconds(ui.screenSeconds));
        for (auto t : {ui.reveal, ui.repeat, ui.heldUntil, ui.lockFrame,ui.scrollFrame, ui.previewKey.expiry,ui.powerDue,ui.toastUntil})
            if (t != Clock::time_point{})
                due = min(due, t);
        int timeout = max(1, int(duration_cast<milliseconds>(due - Clock::now()).count()));
        if (poll(fds.data(), fds.size(), timeout) <= 0)
            continue;
        if (fds[65].revents)
            tick = Clock::now();
        if (fds[67].revents || fds[68].revents)
            ui.checkSerial();
        if (fds[64].revents && ui.netFd>=0)
            ui.netRead();
        if(fds[71].revents || fds[72].revents){
            ui.checkSharing();
            if(ui.page==Sharing)ui.dirty=true;
        }
        if(fds[70].revents)ui.terminalRead(fds[70].fd);
        if (fds[64].revents && ui.page == Sharing && ui.netFd<0 && !ui.serialLive) {
            ui.statusOpen = false;
            if (ui.request==80 || ui.request==96) ui.checkSharing();
            else ui.press(Back);
            continue;
        }
        if (fds[69].revents & POLLIN) ui.pollService();
        if (fds.back().revents & POLLIN) {
            char data[4096];
            while (read(notify, data, sizeof(data)) > 0) {
            }
            discover(devs);
        }
        for (size_t i = 0; i < devs.size(); i++) {
            auto &d = devs[i];
            if (!fds[i].revents)
                continue;
            // One bounded batch per ready touchscreen per turn. Other inputs
            // keep their original order with respect to page/keyboard redraws.
            input_event events[192];
            const auto bytes=read(d.fd,events,d.mt?sizeof events:sizeof events[0]);
            if(bytes<0 && (errno==EINTR || errno==EAGAIN))continue;
            if (bytes<=0 || size_t(bytes)%sizeof(input_event)) {
                close(d.fd);
                d.fd = -1;
                d.down = d.was = false;
                d.pendingX=d.pendingY=-1;
                if(d.mt){ui.resetShade();ui.cancelSlide();ui.resetScroll();ui.dragControl=-1;}
                ui.resetChord();
                ui.clearKeyPreview();
                ui.repeat = {};
                continue;
            }
            for(size_t index=0;index<size_t(bytes)/sizeof(input_event);++index){
            const auto &e=events[index];
#ifndef GRAFIT_UI_TEST
            if(ui.page!=Auth && ui.page!=LockedScreen && ui.page!=WifiKey && !ui.jobLocked && ui.page!=Terminal){
                extern void recovery_sample(int,int,int) asm("recovery_sample");
                recovery_sample(e.type,e.code,e.value);
            }
#endif
            if (e.type == EV_SYN && e.code == SYN_DROPPED) {
                ui.resetShade();
                ui.resetChord();
                ui.clearKeyPreview();
                ui.cancelSlide();
                ui.dragControl=-1;ui.resetScroll();
                d.dropped = true;
                d.pendingX=d.pendingY=-1;
                d.slot=0;
                d.inRange = false;
                d.x = d.y = -1;
                d.was = d.down = false;
                ui.heldUntil={};ui.heldId=-1;ui.dragging=false;
                ui.repeat = {};
            }
            if (d.dropped) {
                if (e.type == EV_SYN && e.code == SYN_REPORT)
                    d.dropped = false;
                continue;
            }
            if ((e.type == EV_KEY && e.value > 0) ||
                (d.mt && e.type == EV_ABS && e.code == ABS_MT_TRACKING_ID && e.value >= 0))
                interacted = true;
            if (d.digitizer && e.type == EV_KEY &&
                (e.code == BTN_TOOL_PEN || e.code == BTN_TOOL_RUBBER)) {
                d.inRange = e.value != 0;
                continue;
            }
            if (e.type == EV_ABS && d.mt) {
                if (e.code == ABS_MT_SLOT)
                    d.slot = e.value;
                if (d.slot)
                    continue;
                if (e.code == ABS_MT_TRACKING_ID)
                    d.down = e.value >= 0;
                if (e.code == ABS_MT_POSITION_X)
                    d.x = e.value;
                if (e.code == ABS_MT_POSITION_Y)
                    d.y = e.value;
            } else if (e.type == EV_REL && d.mouse) {
                if (oldY >= 0)
                    p.flush(oldY, min(p.logicalH, oldY + ui.u(28)));
                oldY = -1;
                interacted = true;
                if (e.code == REL_X)
                    mx = clamp(mx + e.value, 0, p.logicalW - 1);
                if (e.code == REL_Y) {
                    my = clamp(my + e.value, 0, p.logicalH - 1);
                    ui.slideTo(my);
                }
                ui.moveControl(mx,false);ui.fileMotion(mx,my);ui.termMotion(mx,my);

            } else if(e.type==EV_KEY && e.code==BTN_RIGHT && e.value==1 && ui.page==Manager &&
                     !ui.backlightOff&&!ui.jobLocked&&!ui.statusOpen&&ui.overlay==UI::Overlay::None){
                for(auto &btn:ui.buttons)if(btn.hit(mx,my) && btn.id>=EntryFirst && btn.id<EntryFirst+12){
                    ui.contextAt(ui.fileOffset+btn.id-EntryFirst,mx,my);break;
                }
            } else if (e.type == EV_KEY && e.code == BTN_LEFT) {
                ui.tap(mx, my, e.value == 1, false);
            } else if (e.type == EV_KEY)
                ui.key(e.code, e.value);
            else if (e.type == EV_SYN && e.code == SYN_REPORT) {
                if(d.report(ui,p))interacted=true;
            }
            }
            d.motion(ui);
        }
    }
}

// Provided by Recovery's Rust log. Weak so the UI tests link without it.
extern "C" __attribute__((weak)) void recovery_log_note(const char *);
extern "C" __attribute__((weak)) void recovery_log_flush(const char *);
extern "C" __attribute__((weak)) void recovery_log_ready();
extern "C" const char *panel_trace() { return Panel::panel_trace_text().c_str(); }

extern "C" int display(Backend *b, const char *font, int preview) {
    Panel p;
    if (!p.init(font, preview >= 0))
        return 1;
    UI ui(p, b);
    if (preview < 0) {
        if (recovery_log_note && recovery_log_flush) {
            for (size_t at = 0, end; at < Panel::panel_trace_text().size(); at = end + 1) {
                end = Panel::panel_trace_text().find('\n', at);
                if (end == string::npos)
                    end = Panel::panel_trace_text().size();
                recovery_log_note(("panel: " + Panel::panel_trace_text().substr(at, end - at)).c_str());
            }
            recovery_log_note(("display ready on card" + to_string(p.card) + " " + to_string(p.w) + "x" +
                               to_string(p.h))
                                  .c_str());
            // The display is up: stand the watchdog down before the write.
            if (recovery_log_ready) recovery_log_ready();
            recovery_log_flush("first frame");
        }
        if (auto l = i18n::installed(system_locale())) ui.setLocale(l->code);
        ui.turkish = ui.tr;
        return run(ui);
    }
    ui.percentage = 85;
    ui.slot = 1;
    ui.total = 463;
    ui.used = 161;
    ui.tr = ui.turkish = preview >= 100 || preview % 40 >= 10;
    ui.refreshHealth();
    // Preview-only data. Hardware discovery always uses the kernel inventory.
    if (preview >= 100) {
        auto &d = ui.installation;
        d.kind = grafit::InstallKind::LinuxOnly;
        d.valid = d.verified = d.fedora = d.stockSize = d.bootAB = d.recoveryAB = true;
        d.lun = "sda";
        d.root = "userdata";
        d.pool = d.linuxBytes = 0x73d7700000ULL;
        d.capacity = 509666656256ULL;
        auto demo = [&](int index, string name, uint64_t start, uint64_t length) {
            d.partitions.push_back({"sda", "sda" + to_string(index), name, start * 512,
                                    length * 512, "259:" + to_string(index - 16), 0});
        };
        demo(21, "metadata", 131072, 131072);
        demo(31, "super", 1671168, 22020096);
        demo(32, "userdata", 23691264, 971749376);
    }
    if (preview == 99) {
        assert(ui.login);
        ui.login = false; // Simulate the no-account configuration until the login tests.
        ui.draw();
        ui.key(KEY_VOLUMEDOWN, 1);
        assert(ui.selection == 1);
        ui.key(KEY_VOLUMEUP, 1);
        assert(!ui.selection);
        ui.press(Mtp);
        assert(ui.page == Notice && ui.error == 9);
        ui.press(Back);
        ui.press(Shell);
        assert(ui.page == Notice && ui.error == 9);
        ui.press(Back);
        ui.touchPress = true;
        ui.press(Raw);
        assert(ui.page == Disk);
        ui.press(Accept);
        assert(ui.page == Auth);
        ui.turkish = true;
        ui.draw();
        auto hit = [&](string_view key) {
            for (auto btn : ui.buttons)
                if (btn.put == key) {
                    ui.tap(btn.x + 1, btn.y + 1, true, true);
                    return true;
                }
            return false;
        };
        assert(hit("ğ"));
        assert(string_view(ui.previewKey.glyph)=="ğ");
        ui.draw();
        auto key = ui.previewKey.rect;
        auto pop = ui.previewBounds();
        assert(pop.x>=0 && pop.x+pop.w<=ui.W && pop.y>=0 && pop.y+pop.h<=key.y);
        assert(p.pixels[(key.y+key.h/2)*ui.W+key.x+ui.u(4)]==ui.blue);
        ui.previewRelease(ui.previewKey.minimum-milliseconds(1));
        assert(ui.previewKey.expiry==ui.previewKey.minimum);
        ui.previewRelease(ui.previewKey.minimum);
        assert(ui.previewKey.id==-1 && !ui.previewKey.glyph[0]);
        ui.press(Shift);
        ui.draw();
        assert(hit("İ"));
        ui.draw();
        assert(string_view(ui.previewKey.glyph)=="İ" && !ui.shift);
        assert(string_view(ui.pass.data(), ui.len) == "ğİ" && ui.touched);
        ui.erase();
        assert(ui.len == 2);
        ui.press(Show);
        assert(ui.reveal > Clock::now());
        ui.screenLock();
        assert(!ui.len && !ui.pass[0]);
        assert(ui.previewKey.id==-1 && !ui.previewKey.glyph[0]);
        ui.tap(15, 710, true, true);
        ui.tap(15, 690, false, true);
        assert(ui.page == LockedScreen);
        ui.tap(15, 710, true, true);
        ui.tap(15, 110, false, true);
        assert(ui.page==LockedScreen && ui.openingLock);
        ui.slideFrame(Clock::now()+milliseconds(310));
        assert(ui.page == Home);
        ui.planTest();
        ui.press(Lock);
        assert(ui.locked);
        ui.press(Lock);
        assert(!ui.locked);
        ui.go(Settings);
        ui.press(ToggleAuto);
        assert(ui.followLight && !ui.lights.automatic());
        assert(ui.brightness(35) && !ui.followLight && ui.manualBrightness==35);
        ui.press(ToggleAuto);
        ui.press(ToggleAuto);
        assert(!ui.followLight);
        ui.go(Terminal);
        ui.output("a\nb");
        assert(ui.lines.back() == "b");
        for (int r = 0; r < 4; r++) {
            p.rotate(r);
            auto [x, y] = p.logical(0, 0);
            assert(x >= 0 && x < p.logicalW && y >= 0 && y < p.logicalH);
            ui.scale = r >= 2 ? 12 : 6;
            ui.tr = r < 2;
            for (int k = Home; k <= RepairWarning; k++) {
                ui.go(Page(k));
                ui.draw();
                for (auto &btn : ui.buttons)
                    assert(btn.w > 0 && btn.h > 0 && btn.x >= 0 && btn.y >= 0 &&
                           btn.x + btn.w <= ui.W && btn.y + btn.h <= ui.H);
            }
        }
        // Exercise the same PTY byte sequences on touch and evdev.
        int pair[2]{};
        assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) == 0);
        ui.go(Terminal);
        ui.terminalFd = pair[0];
        ui.draw();
        ui.press(CtrlKey);
        ui.press(FirstKey, "c");
        ui.key(KEY_TAB, 1);
        ui.key(KEY_ESC, 1);
        ui.key(KEY_UP, 1);
        ui.key(KEY_END, 1);
        ui.key(KEY_ENTER, 1);
        char received[16]{};
        assert(recv(pair[1], received, sizeof received, MSG_DONTWAIT) == 10);
        assert(string_view(received, 10) == "\003\t\033\033[A\033[F\r");
        ui.press(ChrootPage);
        ui.press(Back);
        assert(ui.page == Terminal && ui.terminalFd == pair[0]);
        close(pair[0]);
        close(pair[1]);
        ui.terminalFd = -1;
        ui.hardwareKeyboard = true;
        ui.go(Terminal);
        ui.draw();
        for (auto &btn : ui.buttons)
            assert(btn.id != SeqKey);
        ui.press(Back);
        ui.press(ToolFirst + 7);
        assert(ui.page == SectionMenu);
        ui.press(SettingsFirst);
        for (int n = 0; n < 7; n++) {
            ui.press(ScaleFirst + n);
            assert(ui.scale == 6 + n);
        }
        ui.press(TimeoutFirst);
        assert(!ui.idle);
        ui.press(ScreenLock);
        assert(ui.page == LockedScreen);
        ui.login = true;
        ui.wake(true);
        assert(ui.page == Auth);
        ui.press(Back);
        assert(ui.page == LockedScreen);
        ui.login = false;
        ui.wake(true);
        ui.press(Reboot);
        assert(ui.page == Confirm && ui.request == Reboot);
        return 0;
    }
    if (preview < 100) {
        p.rotate(preview % 40 / 10);
        ui.go(Page(preview % 10));
    } else {
        p.rotate((preview / 100 - 1) % 4);
        int code = preview % 100;
        ui.go(code <= RepairWarning ? Page(code) : Home);
        if (code >= 30 && code < 38) {
            ui.go(Settings);
            ui.settingsTab = code - 30;
        }
        if (code >= 40 && code <= 54) {
            ui.go(Planner);
            ui.openLayout();
            ui.plan.screen = UI::PlanPage(3000 + code - 40);
            if (code == 54)
                ui.plan.selected = 2;
            if (code == 45) {
                ui.plan.previous = UI::PReview;
                ui.plan.local = true;
            }
        }
        if (code >= 60 && code < 65) {
            ui.go(Diagnostics);
            ui.logTab = code - 60;
        }
        if (code >= 70 && code < 75) {
            ui.go(Code);
            ui.qrIndex = code - 70;
        }
        if (code >= 87 && code <= 95) {
            ui.section = 4;
            ui.netExample();
            ui.go(Network);
            ui.request = Online;
            if (code == 88) {
                ui.go(WifiKey);
                ui.append("sampleonly");
                ui.netSave = true;
            }
            if (code == 89 || code == 90)
                ui.netTab = 1;
            if (code == 90) {
                ui.netBusy = 5;
                ui.downloaded = 800000000;
                ui.downloadSize = 1752790016;
            }
            if (code == 91 || code == 92)
                ui.netTab = 2;
            if (code == 92) {
                ui.netChoice = 11;
                ui.go(NetConfirm);
            }
            if (code == 93 || code == 94)
                ui.netTab = 3;
            if (code == 94)
                ui.remoteInfo = {"0", "demo", "192.0.2.15", "22",
                                 "SHA256:abcdefgh12345678example0000000000abcdefghijk"};
            if (code == 95) {
                ui.netChoice = 5;
                ui.go(NetConfirm);
            }
        }
        if (code == 80) {
            ui.request=Shell;
            ui.go(Terminal);
            ui.mouse = ui.hardwareKeyboard = true;
        }
        if (code == 86) {
            ui.go(Terminal);
            ui.request = Repair;
        }
        if (code == 81)
            ui.light = true;
        if (preview >= 500 && preview <= 619) {
            ui.netExample();
            ui.section = 4;
            ui.go(Network);
            if (code <= 2) {
                ui.go(Usb);
                ui.usbTab = code;
            }
            if (code >= 3 && code <= 6) {
                ui.go(Sharing);
                ui.section = 1;
                ui.request = 77 + code;
            }
            if (code == 7 || code == 8) {
                ui.go(Health);
                ui.healthTab = code == 7 ? 1 : 4;
                ui.health.electrical = "6.00 W · 4.00 V · 1.50 A";
                ui.health.minutes = 48;
                ui.health.eol = 1;
                ui.health.wearA = ui.health.wearB = "0–10%";
            }
            if (code == 9)
                ui.go(FsCheck);
            if (code == 10)
                ui.netTab = 5;
            if (code == 11) {
                ui.netTab = 6;
                ui.profiles = {{"00000000-0000-0000-0000-000000000001", "Studio", "a"}};
                ui.netMessage = "Kayıtlı ağlar";
            }
            if (code == 12 || code == 13) {
                ui.netTab = 4;
                if (code == 13)
                    ui.vaultView = UI::VBackup;
            }
            if (code >= 14 && code <= 17) {
                ui.netTab = 1;
                ui.wizardFilter = code == 15;
                if (code >= 16) {
                    ui.wizardSource = 1;
                    ui.wizardKey = "D:sideload.zip";
                    ui.wizardPlan = {code == 16 ? "ready" : "unsigned",
                                     string(64, 'a'),
                                     "Fedora 45 · KDE · fish · ext4 · 7.4.0-dev",
                                     "userdata",
                                     "8589934592",
                                     "100663296"};
                }
            }
            if (code == 18) {
                ui.netBusy = 5;
                ui.downloaded = 420;
                ui.downloadSize = 1000;
                ui.screenLock();
            }
            if (code == 19) {
                ui.netTab = 6;
                ui.wifiStep = 3;
                ui.profiles = {{"00000000", "Studio", "a"}};
            }
        }
        // Status gallery. Do not probe the development PC for tablet values.
        if (preview >= 700 && preview <= 809 && code < 10) {
            ui.go(Home);
            auto &s = ui.signals;
            s.wlan = s.wifiUp = s.address = s.bluetooth = s.pairedLink = true;
            s.generation = 6;
            s.dbm = -52;
            s.accessory = 73;
            s.memory = 56;
            s.peakMHz = 1850;
            ui.usbStatus = ui.usbLines(0);
            ui.mouse = ui.hardwareKeyboard = ui.pen = true;
            if (code == 1 || code == 2) {
                ui.statusOpen = true;
                ui.statusPage = code - 1;
            }
            if (code == 3) {
                ui.health.cpuHot = true;
                s.memory = 94;
                ui.health.powerHealth = "Overheat";
                ui.health.batteryHealth = "Aşırı sıcak";
                ui.health.batteryTemp = "49 °C";
                ui.health.powerState = "Not charging";
                ui.health.charge = "Şarj olmuyor";
            }
            if (code == 4) {
                ui.go(Transfer);
                ui.operation = 7;
                ui.doneBytes = 420;
                ui.allBytes = 1000;
            }
            if (code == 5)
                ui.health.present = 0;
            if (code == 6) {
                s.wifiUp = false;
                s.wifiBlocked = s.btBlocked = true;
            }
            if (code == 7) {
                ui.light = true;
                ui.statusOpen = true;
            }
            if (code == 8) {
                ui.go(Network);
                ui.netBusy = 12;
            }
            if (code == 9) {
                ui.go(Sharing);
                ui.request = 83;
            }
        }
        if ((preview >= 910 && preview <= 913) || (preview >= 810 && preview <= 813))
            ui.openSection(array{2,5,6,7}[code-10]);
        ui.items = {{true, "Belgeler", "0", "755", "1000", "1000"},
                    {true, "Resimler", "0", "755", "1000", "1000"},
                    {true, "İndirilenler", "0", "755", "1000", "1000"},
                    {true, "Müzik", "0", "755", "1000", "1000"},
                    {true, "Videolar", "0", "755", "1000", "1000"},
                    {true, "Masaüstü", "0", "755", "1000", "1000"}};
        ui.chosen = {false, "Notlar.txt", "143", "644", "1000", "1000"};
        ui.modeBits = 0644;
        ui.diag.current = "Görünen hata kaydı yok";
        ui.diag.previous = "Zaman aşımı · 1";
    }
    switch (ui.page) {
    case Terminal:
    case Chroot:
    case RepairWarning:
        if (ui.request == Repair)
            ui.output("root@recovery / # pwd\n/\nroot@recovery / # ");
        else
            ui.output("\033[96m$\033[0m uname -a\nLinux 7.4.0 aarch64\n\033[96m$\033[0m pwd\n/\n\033[96m$\033[0m df -h\nFilesystem    Size    Used    Available\nRAM           2 GiB   16 KiB  2 GiB\n\033[96m$\033[0m ");
        ui.section = 5;
        break;
    case Manager:
    case Details:
    case Modes:
    case EditName:
        ui.section = 0;
        break;
    case Usb:
        ui.section = 1;
        break;
    case Backup:
        ui.section = 2;
        break;
    case Health:
        ui.section = 3;
        break;
    case Diagnostics:
    case Code:
        ui.section = 4;
        break;
    case Planner:
        ui.section = 6;
        break;
    case Settings:
        ui.section = 7;
        break;
    default:
        break;
    }
    ui.draw();
    printf("P6\n%d %d\n255\n", ui.W, ui.H);
    for (auto c : p.pixels) {
        putchar(c >> 16);
        putchar(c >> 8);
        putchar(c);
    }
    return 0;
}

extern "C" int object_time(int64_t seconds, char *buffer) {
    time_t date = seconds;
    tm utc{};
    if (!gmtime_r(&date, &utc) || utc.tm_year < 70 || utc.tm_year > 8099)
        return 0;
    return int(strftime(buffer, 17, "%Y%m%dT%H%M%SZ", &utc));
}
