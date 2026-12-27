// SPDX-License-Identifier: MIT
// Included inside UI. All authorization decisions originate on the physical panel.
string usbPending, usbCleanup, adbState;
int usbSelected = 0;
bool usbError = false;
bool zipVerified=false, zipBusy=false;
bool dualZip=false, olderZip=false, reviewedOlder=false;
string zipStatus;
string zipProfile;
void zipProgress(string message) {
    zipStatus=message;
    dirty=true;
    draw();
}
void zipCheck(bool install){
    using namespace grafit::fastboot;
    zipVerified=false;
    if(!install)olderZip=reviewedOlder=false;
    zipProfile.clear();
    if(install) sessionLive=false;
    zipBusy=true;
    usbTab=4;
    go(Usb);
    zipProgress(L("ZIP özeti denetleniyor…","Checking ZIP digest…"));
    int last=-1;
    auto progress=[&](unsigned i,unsigned percent){
        int pos=int(i*101+percent);
        if(pos==last || (percent!=100 && last>=0 && pos-last<3))return;
        last=pos;
        zipProgress(string(install?L("Yazma ve doğrulama","Write and verify"):L("Denetleme","Verifying"))+" · "+planName(i)+" · "+to_string(percent)+"%");
    };
    try{
        uke::provision::File file(grafit::fastboot::path);
        struct stat st{};
        require(!fstat(file.fd,&st),"E_ZIP_FILE");
        bool dual=st.st_size==off_t(grafit::fastboot::plasma.bytes);
        if(install)require(dual==dualZip,"E_ZIP_CHANGED");
        dualZip=dual;
        if(!install && grafit::oem::byLength(st.st_size)){
            auto &pkg=grafit::oem::identify(file.fd);
            grafit::oem::verify(file.fd,pkg);
            zipStatus=string(pkg.release)+" · 22/22";
            zipBusy=false;
            dirty=true;
            return;
        }
        if(!install){
#ifndef GRAFIT_UI_TEST
            extern int fastboot_profile(int,char *,size_t) asm("fastboot_profile");
            char summary[768]={};
            if(!fastboot_profile(file.fd,summary,sizeof(summary)))zipProfile=summary;
            int compat=grafit::fastboot::compatibility(file.fd);
            olderZip=dual && compat==1;
            if(compat && !olderZip){
                zipStatus=compat==1?L("E_OLDER · Eski çekirdek","E_OLDER · Older kernel"):L("E_ZIP_VERSION · Sürüm doğrulanamadı","E_ZIP_VERSION · Unverified version");
                zipBusy=false;dirty=true;return;
            }
#endif
            if(!dual && !zipProfile.empty() && st.st_size!=off_t(grafit::fastboot::size)){
                zipStatus=L("Profil okundu · Yazma yetkisi yok","Profile only · Write unavailable");
                zipBusy=false;dirty=true;return;
            }
        }
        if(install)grafit::fastboot::install(file.fd,slot,progress,olderZip&&reviewedOlder);
        else grafit::fastboot::verify(file.fd,progress);
        zipVerified=!install;
        zipStatus=dual?(install?L("Kuruldu · Altı bölüm doğrulandı","Installed · Six partitions verified"):
            "Dev · Rawhide · KDE Plasma · Bash · ext4 · 7.4.0-20"):
            install?L("Kuruldu · Dört bölüm doğrulandı","Installed · Four partitions verified"):
            L("Stable · Fedora Rawhide · KDE · 24.12.26","Stable · Fedora Rawhide · KDE · 24 Dec");
    }catch(const exception &e){
        zipStatus=string(install?L("Kurulum durdu · ","Install stopped · "):L("Reddedildi · ","Rejected · "))+string(t(e.what()));
    }
    zipBusy=false;
    dirty=true;
}
string planName(unsigned i){
    const auto &pkg=dualZip?grafit::fastboot::plasma:grafit::fastboot::stable;
    return to_string(i+1)+"/"+to_string(pkg.count)+" "+pkg.members[i].name;
}
void zipPanel(){
    heading("Fedora / Xiaomi ZIP");
    const bool loaded=access(grafit::fastboot::path,F_OK)==0;
    label(band(3,12),zipStatus.empty()?L("USB veya ADB · Özgün ZIP","USB or ADB · Original ZIP"):zipStatus,19,fg,1);
    if(zipBusy){
        paragraphs(band(27,40),L("İşlem bitene kadar cihazı kapatmayın.","Keep the tablet powered on until the operation finishes."),20,muted);
        return;
    }
    if(!loaded){
        paragraphs(band(19,40),L("Fedora Stable 24.12 veya Dev Plasma 27.12 01.42 ZIP’ini USB belleğe koyun ya da PC’de adb sideload file.zip çalıştırın. İlk adım yalnızca RAM’e kopyalar.","Place the 24 Dec Stable or 27 Dec 01:42 Dev Plasma ZIP on a USB drive or run adb sideload file.zip on the PC. This step only loads the file into RAM."),19,fg);
        chip(band(62,15),736,L("USB bellekten oku","Read USB drive"));
        chip(band(81,15),737,"ADB sideload",true);
    }else{
        if(zipVerified && dualZip){
            paragraphs(band(18,41),L("Temiz kurulum tüm verileri siler. super, userdata, dtbo A+B ve boot A+B değişir. Her iki yuva -20 ile başlar. Mevcut Fedora’ya dönüş ve SSH erişimi kaybolur. Recovery bölümleri korunur.","Erases all data. Replaces super, userdata and both dtbo and boot slots with the -20 system. No Fedora rollback or SSH. Recovery partitions stay intact."),19,red);
        }else if(!zipVerified&&!zipProfile.empty()){
            istringstream s(zipProfile);string line;
            for(int i=0;i<4&&getline(s,line);i++)label(band(16+i*8,8),line,18,fg,1);
            label(band(49,10),L("Doğrulanmamış ZIP · Bölümler korunuyor","Untrusted ZIP · Partitions unchanged"),16,amber(),1);
        }else
        paragraphs(band(18,41),zipVerified?L("Temiz kurulum tüm kullanıcı verilerini siler. super, userdata ve etkin dtbo ile boot değişir. Yedeğinizi ve harici kurtarma yolunuzu doğrulayın.","Clean installation erases all user data. Writes super, userdata and active dtbo and boot. Verify your backups and external recovery path."):L("Fedora kurulumu için dört imaj doğrulanır. Xiaomi firmware ZIP’i yalnızca denetlenir. Bölümlere yazılmaz.","Verify four Fedora images for installation. Xiaomi firmware verification never writes partitions."),19,zipVerified?red:fg);
        if(zipVerified && olderZip && !reviewedOlder)
            chip(band(61,15),741,L("Eski çekirdeği incele · A+B → -20","Review older kernel · A+B → -20"),true);
        else chip(band(61,15),zipVerified?739:738,zipVerified?(dualZip?L("Silme ve iki yuvayı değiştirme onayı","Review erasure of both slots"):L("Yedek aldım · Kurulumu incele","Backup verified · Review install")):L("ZIP’i doğrula","Verify ZIP"),true);
        chip(band(81,15),740,L("RAM kopyasını sil","Discard RAM copy"));
    }
}
string usbQuery(int op, const string &key = {}) {
#ifndef GRAFIT_UI_TEST
    extern int usb_command(Backend *, int, const char *, char *, size_t) asm("usb_command");
    if (b) {
        char out[32769] = {};
        if (usb_command(b, op, key.c_str(), out, sizeof(out)))
            return "!";
        return out;
    }
#else
    (void)key;
    if (op==9) return "SHA256:1234567890123456789012345678901234567890123";
    if (op==10) return "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB";
#endif
    if (op == 0)
        return "device\nconfigured\nhigh-speed\nsuper-speed\nPD\n9.0 V · 1.8 A · 16.2 W\n—";
    if (op == 1)
        return request == 81 ? "42%"
                             : "218EA2903FEC2754A3717B8DA964B44FEB529953EE55501C18BD80A7784017AA";
    if (op == 5)
        return "218EA2903FEC2754A3717B8DA964B44FEB529953EE55501C18BD80A7784017AA";
    if (op == 7)
        return "sideload.zip · 409600 B\t1:2:3\n";
    return "ok";
}
vector<string> usbLines(int op) {
    vector<string> result;
    istringstream input(usbQuery(op));
    for (string s; getline(input, s);)
        result.push_back(s);
    return result;
}
void usbFingerprint(const string &hash, int y) {
    for (int i = 0; i < 2; ++i) {
        string value;
        for (int n = 0; n < 4; ++n)
            value += (n ? "  " : "") + hash.substr(i * 32 + n * 8, 8);
        label(band(y + i * 9, 9), value, 20, fg, 1);
    }
}
void usbDraw() {
    if(usbTab==4){zipPanel();return;}
    if(usbTab==5){
        heading(L("Hizmetler","Services"));
        auto state=fields(serviceStatus(),'\n');
        for(unsigned i=1;i<state.size();++i)label(band(1+9*(i-1),8),state[i],18,fg);
        auto row=band(60,16);
        chip(row.cell(0,0,2,1,u(8)),1058,L("Seri kabuk","Serial shell"));
        chip(row.cell(1,0,2,1,u(8)),OpenSsh,"SSH");
        chip(band(80,16).cell(0,0,2,1,u(8)),OpenNetwork,"Wi-Fi");
        chip(band(80,16).cell(1,0,2,1,u(8)),1059,L("Bağlantılar","Connections"));
        return;
    }
    heading(L("Bağlantılar", "Connections"));
    if (usbTab == 3) {
        const bool serial = request == 82;
        card(band(4, 24), 0, serial ? L("Seri kabuğa izin verilsin mi?", "Allow serial shell?")
                                  : L("ADB erişimine izin verilsin mi?", "Allow ADB access?"),
             serial ? "USB · CDC ACM · 115200 8N1" : "USB · ADB",
             serial ? artwork::serial : artwork::adb, true);
        paragraphs(band(32, 34), serial
            ? L("Bu PC, ukerec ile Wi-Fi, SSH, dosya, yedek ve güncelleme işlemlerini yönetebilir. Yalnız güvendiğiniz PC’ye izin verin. Kabuk alanı geçicidir.",
                "Only trust your own PC. This session can manage Wi-Fi, SSH, files, backups and updates via ukerec. Shell workspace is temporary.")
            : L("ADB, ev klasöründe dosya aktarımına ve tanılara erişir. Yeni bilgisayarın anahtarını ayrıca doğrulayın. Bağlantı kesilince oturum biter.",
                "ADB allows home file transfers and diagnostics. Verify the key of a new computer separately. Disconnecting ends the session."), 20, fg);
        label(band(68, 10), guest() && serial ? L("Geçici RAM oturumu","Temporary RAM session") : netFd>=0 && serial ? L("Mevcut yönetici oturumu", "Current administrator session") : L("Devam etmek için Fedora parolanız gerekir.", "Your Fedora password is required."), 18, muted, 1);
        auto row = band(82, 15);
        chip(row.cell(0,0,2,1,u(10)), UsbTab, L("Vazgeç","Cancel"));
        chip(row.cell(1,0,2,1,u(10)), 636, L("Bir kez izin ver","Allow once"), true);
        return;
    }
    if (usbTab != 2)
        usbCleanup.clear();
    if (usbTab == 0) {
        auto nav = [&](int i) { return band(0, 11).cell(i, 0, 5, 1, u(8)); };
        chip(nav(0), UsbTab, "USB", true);
        chip(nav(1), OpenNetwork, "Wi-Fi");
        chip(nav(2), OpenSsh, "SSH");
        chip(nav(4),1057,L("Hizmetler","Services"));
        chip(nav(3), DeviceInfo, L("Aygıtlar", "Devices"));
    } else {
        choices(band(0, 11), UsbTab, {"USB", L("Bağlantı bilgileri", "Connection details"),
                 L("Güvenilen bilgisayarlar", "Trusted computers")}, usbTab);
    }
    if (usbTab == 0) {
        auto tile = [&](int i) {
            int cols = 2;
            return band(14, 71).cell(i % cols, i / cols, cols, 8 / cols, u(10));
        };
        card(tile(0), Mtp, "MTP", L("Ev klasörü", "Home folder"), artwork::mtp);
        card(tile(1), Raw, L("Linux bölümünü paylaş", "Share Linux volume"),
                        L("Ham disk erişimi", "Raw disk access"), artwork::shareDisk);
        card(tile(2), 620, "ADB", L("Kabuk ve dosya", "Shell and files"), artwork::adb);
        card(tile(3), 621, "ADB sideload", L("ZIP al", "Receive ZIP"),
                        artwork::sideload);
        card(tile(4), 622, L("Seri kabuk", "Serial shell"), serialLive ? (b && status(b,28) ? L("Bağlantı bekleniyor","Waiting for host") : L("Açık · Yönet", "Active · Manage")) : "USB · CDC ACM",
                        artwork::serial);
        card(tile(5), 623, L("MTP + seri kabuk", "MTP + serial shell"), L("Dosya ve kabuk", "Files and shell"),
                        artwork::composite);
        card(tile(6), UsbTab + 1, L("Bağlantı bilgileri", "Connection details"),
             L("Rol, hız ve güç", "Role, speed and power"), artwork::usbSetup);
        card(tile(7), UsbTab + 2, L("Güvenilen bilgisayarlar", "Trusted computers"),
             L("ADB anahtarları", "ADB keys"), artwork::trustedPc);
        chip(band(87,12).cell(0,0,2,1,u(8)),735,"Fedora / Xiaomi ZIP",true);
        toggle(band(87, 12).cell(1,0,2,1,u(8)), ReadToggle, L("Salt okunur MTP", "Read-only MTP"), readOnly);
        return;
    }
    if (usbTab == 1) {
        auto fields = usbLines(0);
        fields.resize(7, "—");
        auto line = [&](int i) { return band(14, 54).cell(0, i, 1, 5); };
        rowInfo(line(0), L("Rol ve durum", "Role and state"), fields[0] + " · " + fields[1]);
        for(int i:{2,3}){
            if(fields[i]=="super-speed-plus")fields[i]="USB 3.2 Gen 2";
            else if(fields[i]=="super-speed")fields[i]="USB 3.2 Gen 1";
            else if(fields[i]=="high-speed")fields[i]="USB 2.0 HS";
        }
        rowInfo(line(1), L("Hız / azami", "Speed / maximum"), fields[2] + " / " + fields[3]);
        rowInfo(line(2), L("Güç kaynağı", "Power source"), fields[4]);
        rowInfo(line(3), L("Ölçülen güç", "Measured power"), fields[5]);
        rowInfo(line(4), L("Harici bölüm", "External volume"), fields[6]);
        auto actions = band(72, 23);
        auto part = [&](int i) { return actions.cell(i, 0, 3, 1, u(10)); };
        illustratedTile(part(0), 624, L("USB yedek", "USB backup"), L("Dosya seç", "Select files"),
                        artwork::usbBackup);
        illustratedTile(part(1), 625, L("USB araçları", "USB tools"),
                        L("Arşiv ve kasa", "Archive and vault"), artwork::usbTools);
        illustratedTile(part(2), 549, L("USB kurulumu", "USB setup"), "ZIP + .asc",
                        artwork::usbSetup);
        return;
    }
    if (b && !authenticated()) {
        usbPending.clear();
        usbCleanup.clear();
        card(band(22, 32), 626, L("Anahtarları yönet", "Manage keys"),
             L("Yönetici hesabıyla açın", "Sign in as an administrator"), artwork::trustedPc, true);
        label(band(61, 15),
              L("Her hesabın ayrı bir güven listesi vardır.",
                "Each account has its own trusted computers."),
              18, muted, 1);
        return;
    }
    if (!usbCleanup.empty()) {
        label(band(18, 14), L("Aktarılan dosyalar silinsin mi?", "Delete staged files?"), 22, red,
              1);
        istringstream input(usbCleanup);
        int y = 35;
        for (string s; getline(input, s); y += 10)
            label(band(y, 10), s.substr(0, s.find('\t')), 19, fg, 1);
        auto row = band(66, 15);
        chip(row.cell(0, 0, 2, 1, u(10)), 634, L("Vazgeç", "Cancel"), true);
        chip(row.cell(1, 0, 2, 1, u(10)), 635, L("Dosyaları sil", "Delete files"));
        return;
    }
    if (usbError)
        label(band(85, 12), L("İşlem başarısız. Yeniden deneyin.", "Operation failed. Try again."),
              18, red, 1);
    else
        chip(band(85, 12), 633, L("Sideload dosyalarını temizle", "Clear sideload files"));
    auto keys = usbLines(5);
    if (keys.empty() || keys.front().size() != 64) {
        card(band(22, 32), 0,
             keys.empty() ? L("Kayıtlı bilgisayar yok", "No saved computers")
                          : L("Anahtarlar okunamadı", "Cannot read keys"),
             L("Yeni bilgisayarı ADB ekranından onaylayın.",
               "Approve a new computer on the ADB screen."),
             artwork::trustedPc);
        usbPending.clear();
        return;
    }
    usbSelected = clamp(usbSelected, 0, int(keys.size()) - 1);
    usbPending = keys[usbSelected];
    auto nav = band(18, 13);
    chip(nav.cell(0, 0, 3, 1, u(8)), usbSelected ? 627 : 0, L("Önceki", "Previous"));
    label(nav.cell(1, 0, 3, 1), to_string(usbSelected + 1) + " / " + to_string(keys.size()), 19, fg,
          1);
    chip(nav.cell(2, 0, 3, 1, u(8)), usbSelected + 1 < int(keys.size()) ? 628 : 0,
         L("Sonraki", "Next"));
    label(band(35, 10), L("Güvenilen bilgisayar · SHA-256", "Trusted computer · SHA-256"), 19, blue,
          1);
    usbFingerprint(usbPending, 46);
    chip(band(71, 13), 629, L("Bu bilgisayarı unut", "Forget this computer"));
}
bool usbSharingDraw() {
    if ((request < 80 || request > 84) && request!=96)
        return false;
    heading(request == 80   ? "ADB"
            : (request == 81 || request==96) ? "ADB sideload"
            : request == 82 ? "USB Serial"
                            : "MTP + Serial");
    if ((request==80 || request==82) && b && status(b,28)) {
        card(band(4,30), 0, L("Bilgisayar bekleniyor", "Waiting for the computer"),
             L("USB veri kablosunu bağlayın", "Connect a USB data cable"),
             request==82 ? artwork::serial : artwork::composite, true);
        paragraphs(band(40,28),L("Bağlantı 20 saniye içinde kurulmazsa izin iptal edilir. Tekrar deneyebilirsiniz.",
                                  "Permission expires after 20 seconds without a connection. You can try again."),20,fg);
        chip(band(74,15),Stop,L("İptal","Cancel"));
        return true;
    }
    if (request >= 82 && request!=96) {
        card(band(4, 30), 0, L("Seri kabuk açık", "Serial shell active"),
             "/dev/ttyACM*   ·   115200   ·   8N1",
             request == 82 ? artwork::serial : artwork::composite, true);
        label(band(39, 13),
              request==82 ? L("RAM · 32 MiB · Geri tuşu oturumu açık tutar", "32 MiB RAM · Back keeps the shell running") : L("Kendi ev klasörünüz · Salt okunur komutlar",
                "Your home folder · Read-only commands"),
              20, fg, 1);
        label(band(53, 12), "help    diag    wifi    power    cpu    usb    log    exit", 18, muted, 1);
        if (request > 82)
            chip(band(72, 15), 0,
                 request == 83 ? L("MTP · Salt okunur", "MTP · Read only")
                               : L("MTP · Yazılabilir", "MTP · Read and write"));
        return true;
    }
    const auto &state = adbState;
    if (state.size() == 64) {
        usbPending = state;
        label(band(1, 13), L("Bu bilgisayara izin verilsin mi?", "Allow this computer?"), 25, fg,
              1);
        label(band(16, 10),
              L("ADB anahtarını karşılaştırın · SHA-256", "Compare the ADB key · SHA-256"), 18,
              muted, 1);
        usbFingerprint(state, 27);
        auto actions = band(51, 15);
        chip(actions.cell(0, 0, 2, 1, u(10)), 630, L("Bir kez izin ver", "Allow once"), true);
        if(request!=96)chip(actions.cell(1, 0, 2, 1, u(10)), 631, L("Güven ve kaydet", "Always allow"));
        chip(band(70, 13), 632, L("Reddet", "Deny"));
        if (usbError)
            label(band(84, 11),
                  L("Kaydedilemedi. Bir anahtar silin.", "Could not save. Remove a key."), 18, red,
                  1);
        return true;
    }
    usbPending.clear();
    bool stage = request == 81 || request==96;
    string statusText = state == "waiting"  ? L("Bilgisayar bekleniyor", "Waiting for a computer")
                        : state == "ready"  ? L("Bağlandı", "Connected")
                        : state == "staged" ? L("Aktarım tamamlandı", "Transfer complete")
                        : state == "failed" || state == "!"
                            ? L("Dosya kaydedilemedi", "File could not be saved")
                            : state;
    card(band(3, 28), 0, statusText, stage ? "adb sideload system.zip" : "adb shell help",
         stage ? artwork::sideload : artwork::adb, true);
    if(request==96){
        paragraphs(band(40,34),L("Aktarım sonrası paylaşımı durdurun. Fedora / Xiaomi ZIP ekranında doğrulayın. Aktarım diske yazmaz.","Stop sharing after transfer. Verify in Fedora / Xiaomi ZIP. The transfer only writes to RAM."),19,fg);
    }else if (stage) {
        label(band(36, 14), "downloads/sideload.zip", 21, fg, 1);
        label(band(52, 13),
              L("Sadece aktarım · Kurulum için imza gerekir",
                "Transfer only · Installation requires signature"),
              18, muted, 1);
        label(band(69, 13), L("İmzayı ADB modunda gönderin.", "Send the signature in ADB mode."),
              18, blue, 1);
    } else {
        label(band(34, 13),
              L("Ev klasörü · Tek dosya · En fazla 1 GiB",
                "Home folder · Single file · 1 GiB maximum"),
              18, muted, 1);
        label(band(49, 11), "adb push report.txt /sdcard/report.txt", 18, fg, 1);
        label(band(62, 11), "adb pull /sdcard/report.txt", 18, fg, 1);
        label(band(75, 11), "adb push system.zip.asc /sideload.zip.asc", 18, fg, 1);
    }
    return true;
}
bool usbPress(int id) {
    if(page==Usb && touchPress && id>=1057&&id<=1059){
        usbTab=id==1057?5:0;dirty=true;
        return id==1058?usbPress(622):true;
    }
    if(id==621 && page==Usb && usbTab==0 && b && touchPress && status(b,22)==1){usbTab=4;zipStatus.clear();zipProfile.clear();zipVerified=false;dirty=true;return true;}
    if (id>=735 && id<=741){
        if(!b || !touchPress || page!=Usb || zipBusy || (id!=735 && usbTab!=4))return true;
        if(id==735){
            usbTab=4; zipStatus.clear();zipProfile.clear();zipVerified=false;dirty=true;return true;
        }
        if(netFd>=0||serialLive){notice(L("Önce ağ ve seri kabuğu durdurun.","Stop networking and serial first."),Usb);return true;}
        if(id==737)endSession();
        action(b,50,nullptr,nullptr);
        if(id==736||id==737){
            zipVerified=false;
            zipProgress(id==736?L("USB okunuyor…","Reading USB…"):L("ADB başlatılıyor…","Starting ADB…"));
            error=action(b,id==736?99:96,nullptr,nullptr);
            zipStatus.clear();zipProfile.clear();
            if(error){zipStatus=L("USB, ZIP boyutu ve boş RAM’i denetleyin.","Check USB, ZIP size and free RAM.");error=0;}
            else if(id==737){request=96;go(Sharing);}
        }else if(id==740){
            if(!action(b,101,nullptr,nullptr)){zipVerified=false;zipStatus.clear();zipProfile.clear();}
        }else if(id==738)zipCheck(false);
        else if(id==741 && zipVerified && dualZip && olderZip){
            reviewedOlder=true;
            zipStatus=L("İki yuva da -20’ye dönecek · Devam için ayrıca onaylayın","Both slots will revert to -20 · Confirm separately to continue");
        }
        else if(id==739 && zipVerified && (!olderZip || reviewedOlder)){
            if(!guest()&&!authenticated()){begin(FileAuth,Usb);return true;}
            request=100;error=0;go(Auth);
        }
        dirty=true;return true;
    }
    if (id < 620 || id > 636)
        return false;
    if (!touchPress)
        return true;
    usbError = false;
    if (page == Usb && usbTab == 3 && id == 636 && (request == 80 || request == 82)) {
        const int mode = request;
        usbTab = 0;
        if (netFd>=0 && mode!=82) {
            notice(L("ADB için önce ağ oturumunu durdurun.", "Stop networking before starting ADB."),Usb);
            return true;
        }
        // A local tap still authorizes this one mode. Keep the active login.
        if (netFd<0 && login && authenticated()) {
            error=action(b,mode==80?105:106,nullptr,nullptr);
            if(error){returnTo=Usb;go(Notice);return true;}
            if(mode==82) serialLive=true;
            else {sessionLive=false;forgetFiles();adbLive=adbAfterLogin;}
            go(Sharing);
            return true;
        }
        if(netFd<0) endSession();
        if (b) {
            action(b, 50, nullptr, nullptr);
            error = action(b, mode == 80 ? 87 : 88, nullptr, nullptr);
            if (error) {
                returnTo = Usb;
                go(Notice);
                return true;
            }
        }
        if((netFd>=0 || guest()) && mode==82){
            request=82;
            serialLive=true;
            go(Sharing);
        }else begin(mode, Sharing);
    } else if (page == Usb && usbTab == 0 && (id == 620 || id == 622)) {
        if(adbLive){request=80;go(Sharing);return true;}
        if(serialLive){
            if(id!=622){notice(L("Önce seri kabuğu durdurun.","Stop serial first."),Usb);return true;}
            request=82;
            go(Sharing);
            return true;
        }
        usbPending.clear();
        request = 80 + id - 620;
        usbTab = 3;
    } else if (page == Usb && usbTab == 0 && id <= 623) {
        usbPending.clear();
        begin(id == 623 && !readOnly ? 84 : 80 + id - 620, Sharing);
    } else if (page == Usb && usbTab == 1) {
        if (id == 624)
            begin(FileAuth, Backup);
        if (id == 625)
            netOpen(4);
    } else if (page == Usb && usbTab == 2) {
        if (id == 633) {
            usbCleanup = usbQuery(7);
            if (usbCleanup.empty() || usbCleanup == "!") {
                notice(usbCleanup.empty() ? L("Sideload dosyası yok.", "No sideload files.")
                                          : L("Dosyalar okunamadı.", "Cannot inspect files."),
                       Usb);
                usbCleanup.clear();
            }
        } else if (id == 634 || id == 635) {
            if (id == 635 && !usbCleanup.empty())
                usbError = usbQuery(8, usbCleanup) != "ok";
            usbCleanup.clear();
        } else if (id == 626)
            begin(FileAuth, Usb);
        else if (id == 627 || id == 628)
            usbSelected += id == 627 ? -1 : 1;
        else if (id == 629 && usbPending.size() == 64) {
            usbError = usbQuery(6, usbPending) != "ok";
            usbPending.clear();
        }
    } else if (page == Sharing && (request == 80 || request == 81 || request==96) && id >= 630 &&
               usbPending.size() == 64) {
        usbError = usbQuery(id - 628, usbPending) != "ok";
        usbPending.clear();
        if (id == 632)
            leave();
    }
    dirty = true;
    return true;
}
