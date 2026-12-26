// SPDX-License-Identifier: MIT
// Part of UI. The broker receives the passphrase once, in the wiped socket frame.
enum VaultView { VMenu, VBackup, VArchives, VInspect, VSnapshots, VConfirm, VStatus, VResult,
    VHistory,VGeneration,VCompare,VMembers,VDiff,VEstimateView,VRawSources,VRawHistory,VRawImage };
enum VaultButton {
    VUsb = 750,
    VSsh,
    VFiles,
    VClean,
    VSnap,
    VSpace,
    VFull,
    VDelta,
    VApply,
    VPrevious,
    VNext,
    VRow,
    VNew = 765,
    VExtract,
    VDone,VEstimate,VGenerations,VVerify,VBrowse,VDifference,VResume,VRoot,VRaw=780
};
string rawAction;
void rawSources() {
    vaultView=VRawSources;
    vaultOffset=0;
    vaultRows={"boot_a","boot_b","vendor_boot_a","vendor_boot_b","dtbo_a","dtbo_b","vbmeta_a","vbmeta_b"};
    rawAction.clear();
}
int vaultMask=15;
string vaultId,vaultOther,vaultSource,vaultDestination;
bool vaultPathInput=false;
string vaultScope()const{return vaultMask==15?"":"@"+to_string(vaultMask);}
string vaultPrefix()const{return vaultMask==15?"":vaultScope()+":";}
string vaultRoot(int i) const {
    return array<string,4>{"~/","/etc","/usr + /opt","/var/lib"}[i];
}
string vaultSelection()const {
    string s;
    for(int i=0;i<4;i++)if(vaultMask&(1<<i))s+=(s.empty()?"":"   ·   ")+vaultRoot(i);
    return s;
}
VaultView vaultView = VMenu;
int vaultOp = 0, vaultOffset = 0;
bool vaultSsh = false;
string vaultHost, vaultName, vaultTitle, vaultNote;
vector<string> vaultRows;
void vaultClear() {
    rawAction.clear();
    vaultMask=15;vaultId.clear();vaultOther.clear();vaultSource.clear();
    vaultDestination.clear();vaultPathInput=false;
    vaultView = VMenu;
    vaultOp = vaultOffset = 0;
    vaultSsh = false;
    vaultHost.clear();
    vaultName.clear();
    vaultTitle.clear();
    vaultNote.clear();
    vaultRows.clear();
}
bool vaultBack() {
    if (netTab != 4 || netBusy || (page != Network && page != WifiKey))
        return false;
    if (page == WifiKey) {
        error = 0;
        vaultPathInput=false;
        vaultHost.clear();
        go(Network);
        return true;
    }
    if (vaultView == VMenu)
        return false;
    if(vaultView==VRawSources){vaultView=VBackup;dirty=true;return true;}
    if(vaultView==VRawHistory){rawSources();dirty=true;return true;}
    if(vaultView==VRawImage){vaultView=VRawHistory;dirty=true;return true;}
    if(vaultView==VConfirm&&vaultOp==48){
        vaultView=rawAction=="backup"?VRawSources:VRawImage;dirty=true;return true;
    }
    if(vaultView==VGeneration||vaultView==VCompare){
        vaultView=VHistory;vaultOffset=0;dirty=true;return true;
    }
    if(vaultView==VHistory||vaultView==VEstimateView){
        vaultView=VBackup;dirty=true;return true;
    }
    if(vaultView==VMembers||vaultView==VDiff){netSend(59,vaultPrefix());return true;}
    if(vaultView==VConfirm&&vaultOp==56){vaultView=VMembers;dirty=true;return true;}
    if (vaultView == VInspect) {
        netSend(45);
        return true;
    }
    if (vaultView == VConfirm && (vaultOp == 52 || vaultOp == 51)) {
        netSend(50);
        return true;
    }
    if (vaultView == VConfirm && vaultOp == 47) {
        vaultView = VInspect;
        dirty = true;
        return true;
    }
    vaultClear();
    dirty = true;
    return true;
}
string vaultSize(const string &s) {
    auto value = strtoull(s.c_str(), nullptr, 10);
    if (value < 1024)
        return to_string(value) + " B";
    return readableSize(value);
}
void vaultReply(int op, int code, const string &data) {
    vaultOffset = 0;
    vaultRows.clear();
    vaultView = VResult;
    vaultTitle = L("İşlem tamamlandı", "Completed");
    vaultNote.clear();
    if (code) {
        vaultTitle = L("İşlem tamamlanamadı", "Operation failed");
        if (data == "space")
            vaultNote = L("Pil sağlığını, şarjı (en az %40), boş alanı (Fedora'da 8 GiB) ve arşiv "
                          "sınırını kontrol edin. Hedefte 2 GiB boş kalmalı.",
                          "Check battery health, charge (at least 40%), Fedora space (8 GiB) and "
                          "archive limits. Leave 2 GiB free on the destination.");
        else if(op==48)
            vaultNote=L("ext4 USB diski ve parolayı kontrol edin. Yalnızca desteklenen, kullanılmayan bölümler okunabilir. Var olan dosyalar korunur.",
                "Check the ext4 USB drive and passphrase. Only supported, idle partitions can be read. Existing files are preserved.");
        else if (data == "offline")
            vaultNote = L(
                "Wi-Fi, SSH adresi, kayıtlı sunucu anahtarı ve id_ed25519 dosyasını kontrol edin.",
                "Check Wi-Fi, the SSH destination, known_hosts and id_ed25519.");
        else if (op == 42 || op == 44)
            vaultNote = L("Aynı hedefteki tam yedeği ve zincirdeki dosyaları kontrol edin. "
                          "Gerekirse yeni bir tam yedek alın.",
                          "Check the full backup and every link on the same destination. Start a "
                          "new full backup if needed.");
        else if (op == 41)
            vaultNote = L("Ana ekrana dönün, USB diski takın ve Yedekleme üzerinden açın. ext4 "
                          "veya exFAT gerekir.",
                          "Return home, attach an ext4 or exFAT drive and open through Backup.");
        else if(op>=53)
            vaultNote=op==59?L("Bu seçim için yerel USB yedek kaydı yok. Önce tam yedek alın.",
                "No USB history found for this selection. Make a full backup first."):
                L("USB zincirini, parolayı, boş alanı ve hedef adını kontrol edin. Var olan dosyaların üzerine yazılmaz.",
                  "Check the USB chain, passphrase, space and target name. Existing files are never overwritten.");
        else if (op >= 50)
            vaultNote = L("Btrfs kök alt birimi ve anlık görüntü desteği gerekir.",
                          "A Btrfs root subvolume and snapshot support are required.");
        else if (op == 46 || op == 47)
            vaultNote = L("Arşiv okunamadı. Bağlantı, özel dosya ve güvensiz yollar reddedilir. En "
                          "çok 10.000 öğe ve 8 GiB.",
                          "Cannot read archive. Links, special files and unsafe paths are "
                          "rejected. Limit of 10,000 entries and 8 GiB.");
        else
            vaultNote = L("Fedora araçlarını ve erişim izinlerini kontrol edin.",
                          "Check Fedora utilities and permissions.");
        return;
    }
    if(op==48){
        if(rawAction=="list"){
            vaultView=VRawHistory;
            for(auto &line:fields(data,'\n'))
                if(fields(line,'\t').size()==2)vaultRows.push_back(line);
        }else{
            vaultTitle=rawAction=="export"?L("İmaj USB’ye çıkarıldı","Image exported to USB"):
                rawAction=="backup"?L("Bölüm yedeği doğrulandı","Partition backup verified"):
                L("İmaj doğrulandı","Image verified");
            vaultNote=data;
        }
    }else if(op==59){
        vaultView=VHistory;
        for(auto &id:fields(data,'\n'))if(id.size()==36&&id.find_first_not_of("0123456789abcdefABCDEF-")==string::npos)
            vaultRows.push_back(id);
        reverse(vaultRows.begin(),vaultRows.end());
    }else if(op==53){
        vaultTitle=L("USB zinciri doğrulandı","USB chain verified");
        vaultNote=vaultId+"   ·   SHA-256";
    }else if(op==57){
        vaultView=VEstimateView;
        for(auto &entry:fields(data,' ')){
            auto at=entry.find('=');
            if(at!=string::npos)vaultRows.push_back(vaultSize(entry.substr(at+1)));
        }
        if(vaultRows.size()!=3){vaultView=VResult;vaultRows.clear();vaultTitle=L("Tahmin yok","Estimate unavailable");}
    }else if(op==54||op==55){
        vaultView=op==54?VDiff:VMembers;
        for(auto &line:fields(data,'\n'))
            if(fields(line,'\t').size()==3||line=="[truncated]")vaultRows.push_back(line);
    }else if(op==56){
        vaultTitle=L("Dosya geri yüklendi","File restored");
        vaultNote=vaultDestination+"\n"+data.substr(data.find("SHA256")!=string::npos?data.find("SHA256"):0);
    }else if (op == 40) {
        auto v = fields(data, '\t');
        if (v.size() != 4)
            return;
        if (vaultOp == 49) {
            vaultView = VConfirm;
            vaultTitle = L("Paket önbelleğini temizle", "Clear package cache");
            vaultNote = L("DNF önbelleğinin tamamı ", "Total DNF cache ") + vaultSize(v[3]) +
                        L(". Yalnızca indirilen RPM paketleri silinir. Kurulu uygulamalar ve "
                          "kişisel dosyalar korunur.",
                          ". Removes downloaded RPM packages only. Installed apps and personal "
                          "files stay intact.");
        } else {
            vaultView = VStatus;
            vaultRows = {
                vaultSize(v[0]), v[1] == "0" ? L("Bağlı değil", "Not mounted") : vaultSize(v[1]),
                v[2] == "1" ? L("Destekleniyor", "Supported") : L("Desteklenmiyor", "Unavailable"),
                vaultSize(v[3])};
        }
    } else if (op == 45 || op == 50) {
        vaultView = op == 45 ? VArchives : VSnapshots;
        if (!data.empty())
            vaultRows = fields(data, '\n');
    } else if (op == 46) {
        vaultView = VInspect;
        vaultRows = fields(data, '\n');
        auto values = fields(vaultRows.front(), '\t');
        vaultRows.erase(vaultRows.begin());
        if (values.size() == 2)
            vaultTitle = values[0] + L(" öğe   ·   ", " entries   ·   ") + vaultSize(values[1]);
        if (values.size() == 2 && strtoull(values[0].c_str(), nullptr, 10) > vaultRows.size())
            vaultTitle += L("   ·   İlk ", "   ·   First ") + to_string(vaultRows.size());
    } else if ((op >= 41 && op <= 44)||op==58) {
        vaultTitle = L("SHA-256 doğrulandı", "SHA-256 verified");
        vaultNote = (vaultSsh ? string("~/UkeRecovery/") : string("USB  ·  /")) + "   ·   *.sha256";
        auto chain = fields(data, '\n');
        for (auto i = chain.rbegin(); i != chain.rend(); ++i) {
            auto link = fields(*i, ' ');
            if (link.size() == 2)
                vaultRows.push_back(link[0] + ".tar.gpg");
        }
    } else if (op == 49) {
        vaultNote = L("Açılan alan   ·   ", "Space released   ·   ") + vaultSize(data);
    } else if (op == 47 || op == 51 || op == 52) {
        vaultTitle = op == 47   ? L("Dosyalar çıkarıldı", "Files extracted")
                     : op == 51 ? L("Salt okunur görüntü oluşturuldu", "Read-only snapshot created")
                                : L("Yazılabilir kopya oluşturuldu", "Writable clone created");
        vaultNote = data;
    }
}
void vaultInput() {
    bool address = vaultPathInput||(vaultSsh && vaultHost.empty());
    heading(vaultPathInput?L("Yeni dosya yolu","New file path"):address ? L("SSH hedefi", "SSH destination")
                    : L("Yedek parolası", "Backup passphrase"));
    auto a = content();
    a.h = keyboardTop() - a.y - u(8);
    a = a.pad(vertical ? u(5) : a.w / 7, max(0, (a.h - u(244)) / 2));
    auto part = [&](int i) { return a.cell(0, i, 1, 4, u(7)); };
    label(part(0),
          vaultOp==48?vaultId+"   ·   AES-256-GCM":
          vaultPathInput?vaultSource:address ? "SSH   ·   ~/.ssh/id_ed25519   ·   known_hosts"
                  : (vaultSsh ? vaultHost : "USB   ·   "+vaultSelection()) + "   ·   GnuPG / AES-256",
          19, fg, 1);
    Rect r = part(1);
    panel(r, alt);
    string mask;
    for (size_t i = 0; i < len; ++i)
        if ((pass[i] & 192) != 128)
            mask += "•";
    if (!address) {
        int w = r.w / 5;
        chip({r.x + r.w - w, r.y, w, r.h}, Show, Clock::now() < reveal ? t("Hide") : t("Show"));
        r.w -= w;
    }
    string hint = vaultPathInput?"home/restored.txt":address ? "user@nas.local" : L("En az 12 karakter", "At least 12 characters");
    label(r.pad(u(12), 0),
          !len                               ? string_view(hint)
          : address || Clock::now() < reveal ? string_view(pass.data(), len)
                                             : string_view(mask),
          20, len ? fg : muted);
    label(part(2),
          error     ? L("Girdiyi kontrol edin.", "Check your input.")
          : vaultOp==48&&rawAction!="backup"?L("Yedek parolasını girin.","Enter the backup passphrase.")
          : vaultPathInput?L("Mevcut klasörde yeni bir ad seçin.","Choose a new name in an existing folder.")
          : address ? L("Kayıtlı sunucu ve anahtar gerekir.", "Requires a known host and key.")
                    : L("Bu parolayı saklayın. Kurtarılamaz.",
                        "Keep your passphrase. It cannot be recovered."),
          17, error ? red : muted, 1);
    chip(part(3), Unlock,
         address ? L("Devam", "Continue") : vaultOp==56?L("Geri yükle","Restore"):
         vaultOp==48&&rawAction=="verify"?L("Doğrula","Verify"):
         vaultOp==48&&rawAction=="export"?L("İmajı çıkar","Export image"):
         vaultOp==54?L("Karşılaştır","Compare"):vaultOp==55?L("İçeriği aç","Browse members"):
         L("Şifrele ve yedekle", "Encrypt and back up"), true);
}
void vaultSubmit() {
    if (page != WifiKey || netTab != 4 || netBusy ||
        !((vaultOp>=41&&vaultOp<=44)||(vaultOp>=54&&vaultOp<=56)||vaultOp==58||vaultOp==48))
        return;
    error = 0;
    dirty = true;
    if(vaultPathInput){
        string path(pass.data(),len);
        if(!path.starts_with("home/")||path.find_first_of("|\\\r\n\t")!=string::npos){
            error=1;return;
        }
        for(auto &part:fields(path,'/'))if(part.empty()||part=="."||part==".."){error=1;return;}
        if(path.size()+vaultSource.size()+vaultPrefix().size()+vaultId.size()+15>512){error=1;return;}
        vaultDestination=path;vaultPathInput=false;
        vaultTitle=L("Tek dosyayı geri yükle","Restore one file");
        vaultNote=vaultSource+"\n→ "+vaultDestination+"\n"+
            L("Var olan dosyalar korunur.","Existing files are preserved.");
        vaultView=VConfirm;go(Network);return;
    }
    if (vaultSsh && vaultHost.empty()) {
        string_view host(pass.data(), len);
        auto at = host.find('@');
        if (len > 160 || at == 0 || at == string_view::npos || at + 1 >= len ||
            at != host.rfind('@') ||
            host.find_first_not_of(
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-@") !=
                string_view::npos ||
            !isalnum(static_cast<unsigned char>(host[0])) ||
            !isalnum(static_cast<unsigned char>(host[at + 1]))) {
            error = 1;
            return;
        }
        vaultHost = host;
        wipe();
        symbol = shift = false;
        return;
    }
    size_t chars = 0;
    for (size_t i = 0; i < len; ++i)
        if ((pass[i] & 192) != 128)
            ++chars;
    if (chars < 12) {
        error = 1;
        return;
    }
    remoteInfo.clear();
    string arg=(vaultSsh?vaultHost:vaultScope())+"|";
    if(vaultOp==48)arg=rawAction+"|"+vaultId+"|";
    if(vaultOp==54)arg=vaultPrefix()+vaultId+"|"+vaultOther+"|";
    if(vaultOp==55)arg=vaultPrefix()+vaultId+"|";
    if(vaultOp==56)arg=vaultPrefix()+vaultId+"|"+vaultSource+"|"+vaultDestination+"|";
    if(arg.size()+len>512){error=1;return;}
    netSend(vaultOp, arg, true);
    if (netFd >= 0)
        go(Network);
}
void vaultAction(int id) {
    if (page != Network || netTab != 4 || netBusy)
        return;
    dirty = true;
    if (id == VDone) {
        if(vaultView==VEstimateView||vaultView==VHistory||vaultView==VMembers||vaultView==VDiff||vaultView==VRawHistory){
            vaultBack();return;
        }
        vaultClear();
        return;
    }
    if (id == VPrevious || id == VNext) {
        vaultOffset = clamp(vaultOffset + (id == VNext ? 4 : -4), 0,
                            max(0, (int(vaultRows.size()) - 1) / 4 * 4));
        return;
    }
    if (vaultView == VMenu) {
        vaultClear();
        remoteInfo.clear();
        if (id == VUsb || id == VSsh) {
            vaultSsh = id == VSsh;
            vaultView = VBackup;
        } else if (id == VFiles)
            netSend(45);
        else if (id == VSnap)
            netSend(50);
        else if (id == VClean || id == VSpace) {
            vaultOp = id == VClean ? 49 : 40;
            netSend(40);
        }
        return;
    }
    if(vaultView==VBackup&&!vaultSsh){
        if(id==VRaw){rawSources();return;}
        if(id>=VRoot&&id<VRoot+4){
            int next=vaultMask^(1<<(id-VRoot));if(next)vaultMask=next;return;
        }
        if(id==VEstimate){netSend(57,vaultPrefix());return;}
        if(id==VGenerations){netSend(59,vaultPrefix());return;}
        if(id==VResume){vaultOp=58;error=0;go(WifiKey);return;}
    }
    if(vaultView==VRawSources&&id==VGenerations){
        vaultOp=48;rawAction="list";netSend(48,"list");return;
    }
    if((vaultView==VRawSources||vaultView==VRawHistory)&&id>=VRow&&id<VRow+4){
        int i=vaultOffset+id-VRow;
        if(i>=int(vaultRows.size()))return;
        vaultId=fields(vaultRows[i],'\t').front();
        if(vaultView==VRawHistory){vaultView=VRawImage;return;}
        vaultOp=48;rawAction="backup";vaultView=VConfirm;
        vaultTitle=vaultId+"   →   USB";
        vaultNote=L("Bölümün tamamı salt okunur biçimde alınır ve USB’ye şifrelenerek kaydedilir. Açılış yuvaları değişmez.",
            "Read the complete partition and save an encrypted image on USB. Both boot slots stay unchanged.");
        return;
    }
    if(vaultView==VRawImage&&(id==VVerify||id==VExtract)){
        vaultOp=48;
        if(id==VVerify){rawAction="verify";error=0;go(WifiKey);return;}
        rawAction="export";vaultView=VConfirm;
        vaultTitle=L("Şifresiz imajı USB’ye çıkar","Export unencrypted image to USB");
        vaultNote=vaultId+".img\n"+L("Yeni dosyayı USB diske erişen herkes okuyabilir. Hiçbir bölüme yazılmaz.",
            "Anyone with access to the drive can read this new file. No partition will be written.");
        return;
    }
    if((vaultView==VHistory||vaultView==VCompare||vaultView==VMembers)&&id>=VRow&&id<VRow+4){
        int i=vaultOffset+id-VRow;
        if(i>=int(vaultRows.size()))return;
        if(vaultView==VHistory){vaultId=vaultRows[i];vaultView=VGeneration;return;}
        if(vaultView==VCompare){
            vaultOther=vaultRows[i];if(vaultId==vaultOther)return;
            vaultOp=54;error=0;go(WifiKey);return;
        }
        auto row=fields(vaultRows[i],'\t');
        if(row.size()!=3||row[0]!="file"||row[2].find('|')!=string::npos)return;
        vaultSource=row[2];vaultOp=56;vaultPathInput=true;error=0;
        go(WifiKey);
        auto leaf=vaultSource.substr(vaultSource.rfind('/')+1);
        append(leaf.size()<140?"home/restored-"+leaf:"home/restored-file");
        return;
    }
    if(vaultView==VGeneration){
        if(id==VVerify)netSend(53,vaultPrefix()+vaultId);
        if(id==VBrowse){vaultOp=55;error=0;go(WifiKey);}
        if(id==VDifference){vaultView=VCompare;vaultOffset=0;}
        return;
    }
    if (vaultView == VBackup && (id == VFull || id == VDelta)) {
        vaultOp = (vaultSsh ? 43 : 41) + (id == VDelta);
        vaultHost.clear();
        error = 0;
        go(WifiKey);
        return;
    }
    if (vaultView == VConfirm && id == VApply && touchPress) {
        if(vaultOp==56||vaultOp==48){error=0;go(WifiKey);return;}
        if (vaultOp == 47 || vaultOp == 52)
            netSend(vaultOp, vaultName);
        else if (vaultOp == 49 || vaultOp == 51)
            netSend(vaultOp);
        return;
    }
    if (vaultView == VInspect && id == VExtract) {
        vaultView = VConfirm;
        vaultOp = 47;
        vaultNote =
            L("Dosyalar ev dizininde yeni bir Uke-… klasörüne çıkarılır. Var olan dosyalar "
              "değiştirilmez.",
              "Files will go into a new Uke-… folder in your home. Existing files are preserved.");
    } else if (vaultView == VSnapshots && id == VNew) {
        vaultView = VConfirm;
        vaultOp = 51;
        vaultTitle = L("Salt okunur anlık görüntü", "Read-only snapshot");
        vaultNote = L("Kök alt biriminin yerel kopyası alınır. İç içe alt birimler dahil değildir. "
                      "Aynı disktedir.",
                      "Makes a local copy of the root subvolume on the same drive. Nested "
                      "subvolumes are excluded.");
    } else if ((vaultView == VArchives || vaultView == VSnapshots) && id >= VRow && id < VRow + 4) {
        int i = vaultOffset + id - VRow;
        if (i >= int(vaultRows.size()))
            return;
        vaultName = vaultRows[i];
        if (vaultView == VArchives)
            netSend(46, vaultName);
        else {
            vaultOp = 52;
            vaultView = VConfirm;
            vaultTitle = L("Yazılabilir kopya", "Writable clone");
            vaultNote =
                vaultName + "\n" +
                L("Ayrı bir alt birim oluşturulur. Çalışan sistem ve önyükleme seçimi değişmez.",
                  "A separate subvolume is created. The running system and boot selection stay "
                  "unchanged.");
        }
    }
}
void vaultDraw() {
    int gap = u(9);
    if (netBusy) {
        card(band(32, 28), 0,
             netBusy >= 41 && netBusy <= 44
                 ? L("Şifreli yedek hazırlanıyor", "Preparing encrypted backup")
                 : L("İşlem sürüyor", "Working"),
             L("Gücü ve bağlantıları koruyun.", "Keep power and storage connected."),
             artwork::encryptedBackup);
        return;
    }
    auto barButton = [&](int pos, int id, string title, bool active = false) {
        chip(band(86, 13).cell(pos, 0, 3, 1, gap), id, title, active);
    };
    auto pager = [&](int id, string title) {
        barButton(0, vaultOffset ? VPrevious : 0, L("Önceki", "Previous"));
        barButton(1, id, title, id != VDone);
        barButton(2, vaultOffset + 4 < int(vaultRows.size()) ? VNext : 0, L("Sonraki", "Next"));
    };
    if (vaultView == VMenu) {
        int cols = vertical ? 2 : 3;
        auto tile = [&](int i, int id, string title, string sub, int art) {
            illustratedTile(band(14, 84).cell(i % cols, i / cols, cols, 6 / cols, gap), id, title,
                            sub, art);
        };
        tile(0, VUsb, L("USB yedeği", "USB backup"), "ext4   ·   exFAT", artwork::usbBackup);
        tile(1, VSsh, L("Ağ yedeği", "Network backup"), "SSH   ·   AES-256", artwork::netBackup);
        tile(2, VFiles, L("Arşivler", "Archives"), "ZIP   ·   TAR   ·   7z", artwork::archive);
        tile(3, VClean, L("Önbellek", "Cache"), L("DNF paketleri", "DNF packages"),
             artwork::cleanCache);
        tile(4, VSnap, L("Anlık görüntü", "Snapshots"), "Btrfs", artwork::snapshot);
        tile(5, VSpace, L("Depolama", "Storage"), "UFS   ·   USB", artwork::storage);
        return;
    }
    if (vaultView == VBackup) {
        if(!vaultSsh){
            label(band(14,9),L("USB   ·   Her seçimin ayrı yedek zinciri vardır","USB   ·   Each selection has its own backup chain"),19,blue,1);
            for(int i=0;i<4;i++){
                bool checked=vaultMask&(1<<i);
                chip(band(25,24).cell(i%2,i/2,2,2,gap),VRoot+i,(checked?"✓   ":"□   ")+vaultRoot(i),checked);
            }
            label(band(50,8),L("Önyükleme, bellenim, bilinen anahtarlar ve önbellekler hariç.",
                               "Excludes boot, firmware, known keys and caches."),16,muted,1);
            chip(band(60,15).cell(0,0,3,1,gap),VFull,L("Tam yedek","Full backup"),true);
            chip(band(60,15).cell(1,0,3,1,gap),VDelta,L("Artımlı yedek","Incremental"));
            chip(band(60,15).cell(2,0,3,1,gap),VRaw,L("Ham bölüm","Raw partition"));
            barButton(0,VEstimate,L("Boyut tahmini","Estimate"));
            barButton(1,VGenerations,L("Yedekler","Generations"));
            barButton(2,VResume,L("Zinciri sürdür","Resume chain"));
            return;
        }
        label(band(14, 10), vaultSsh ? "SSH   ·   ~/UkeRecovery/" : "USB   ·   ext4 / exFAT", 22,
              blue, 1);
        paragraphs(band(26, 30),
                   L("Fedora dosyaları ve bu hesabın ev dizini. Önyükleme, bellenim, bilinen "
                     "anahtarlar ve önbellekler hariç. Kişisel dosyalar hassas bilgi içerebilir.",
                     "Fedora files and this account’s home. Excludes boot, firmware, known keys "
                     "and caches. Personal files may contain sensitive data."),
                   17, muted);
        card(band(57, 19), VFull, L("Tam dosya yedeği", "Full file backup"),
             "/etc   ·   /usr   ·   /opt   ·   /var/lib   ·   ~/ ", artwork::fullBackup);
        card(band(79, 19), VDelta, L("Artımlı yedek", "Incremental backup"),
             L("Aynı hedefteki zinciri doğrula ve devam et",
               "Verify and extend the chain on the same destination"),
             artwork::deltaBackup);
        return;
    }
    if(vaultView==VRawImage){
        label(band(15,13),vaultId+".ukeraw",18,blue,1);
        card(band(32,20),VVerify,L("İmajı doğrula","Verify image"),"AES-256-GCM   ·   SHA-256");
        card(band(56,20),VExtract,L("USB’ye dosya olarak çıkar","Export as a file on USB"),
             L("Yeni, şifresiz .img dosyası","New unencrypted .img file"));
        return;
    }
    if (vaultView == VConfirm) {
        label(band(14, 15), vaultOp == 47 ? vaultName : vaultTitle, 21, fg, 1);
        paragraphs(band(34, 33), vaultNote, 18, muted);
        label(band(69, 8),
              L("Onay için cihazın ekranına dokunun.", "Confirm on the built-in touchscreen."), 16,
              muted, 1);
        chip(band(78, 18).cell(0, 0, 2, 1, gap), Back, L("Vazgeç", "Cancel"));
        chip(band(78, 18).cell(1, 0, 2, 1, gap), VApply,
             vaultOp == 56 || vaultOp==48 ? L("Devam","Continue")
             : vaultOp == 49   ? L("Paketleri temizle", "Clean packages")
             : vaultOp == 47 ? L("Çıkar", "Extract")
                             : L("Oluştur", "Create"),
             true);
        return;
    }
    if(vaultView==VEstimateView&&vaultRows.size()==3){
        label(band(14,12),vaultSelection(),18,blue,1);
        string labels[]={L("Kaynak","Source"),L("Tam yedek + pay","Full + reserve"),L("USB boş alan","USB free")};
        for(int i=0;i<3;i++)rowInfo(band(29,42).cell(0,i,1,3),labels[i],vaultRows[i]);
        label(band(73,10),L("Tahmin, hariç tutulan dosyaları da sayar.","Estimate includes excluded files."),16,muted,1);
        barButton(1,VDone,L("Geri","Back"));return;
    }
    if(vaultView==VGeneration){
        label(band(14,10),vaultId,18,blue,1);
        label(band(25,9),vaultSelection(),17,muted,1);
        card(band(37,18),VVerify,L("Zinciri doğrula","Verify chain"),"USB   ·   SHA-256");
        if(vaultMask&1){
            card(band(58,18),VBrowse,L("Ev dosyaları","Home files"),
                L("Seçilen arşivden bir dosya geri yükle","Restore a file from this archive"));
            if(vaultRows.size()>1)
                chip(band(81,15),VDifference,L("İki arşivin ev dosyalarını karşılaştır","Compare home files in two archives"));
        }else label(band(61,20),L("Ev dizini bu yedeğe dahil değil.","This backup excludes home files."),17,muted,1);
        return;
    }
    if (vaultView == VStatus && vaultRows.size() == 4) {
        string titles[] = {L("UFS boş alan", "UFS free"), L("USB boş alan", "USB free"),
                           L("Btrfs anlık görüntü", "Btrfs snapshots"),
                           L("DNF önbelleği", "DNF cache")};
        for (int i = 0; i < 4; i++)
            rowInfo(band(14, 53).cell(0, i, 1, 4), titles[i], vaultRows[i]);
        label(band(70, 11),
              L("USB için ana ekrandan Yedekleme'yi açın.", "For USB, enter Backup from Home."), 17,
              muted, 1);
        chip(band(86, 13), VDone, L("Tamam", "Done"), true);
        return;
    }
    if (vaultView == VResult && vaultRows.empty()) {
        label(band(17, 16), vaultTitle, 23, netFailed ? red : mint, 1);
        paragraphs(band(37, 38), vaultNote, 18, fg);
        chip(band(84, 14), VDone, L("Tamam", "Done"), true);
        return;
    }
    string top = vaultView==VRawSources?L("Bölüm seçin   ·   ext4 USB","Choose a partition   ·   ext4 USB")
                 : vaultView==VRawHistory?L("Şifreli bölüm yedekleri","Encrypted partition backups")
                 : vaultView==VHistory?L("USB yedekleri","USB backups")+"   ·   "+vaultSelection()
                 : vaultView==VCompare?L("İkinci arşivi seçin","Select second archive")
                 : vaultView==VMembers?L("Geri yüklemek için bir ev dosyası seçin","Choose a home file to restore")
                 : vaultView==VDiff?L("Seçilen arşivlerde farklı olan ev dosyaları","Home files differing between the selected archives")
                 : vaultView == VArchives
                     ? L("USB ve indirilen arşivler", "USB and downloaded archives")
                 : vaultView == VSnapshots
                     ? L("Btrfs   ·   Kopyalamak için seçin", "Btrfs   ·   Select to clone")
                 : vaultView == VResult ? vaultTitle + "   ·   " + vaultNote
                                        : vaultTitle;
    label(band(13, 11), top, 19, blue, 1);
    auto area = band(25, 59);
    if (vaultRows.empty())
        label(area, vaultView==VDiff?L("Ev dosyalarında fark yok.","No differences in these home files."):
             L("Henüz öğe yok.", "No items yet."), 19, muted, 1);
    for (int i = 0; i < 4 && vaultOffset + i < int(vaultRows.size()); ++i) {
        auto &item = vaultRows[vaultOffset + i];
        auto r = area.cell(0, i, 1, 4, u(6));
        if(vaultView==VRawSources){
            string size=item.starts_with("dtbo")?"24 MiB":item.starts_with("vbmeta")?"128 KiB":"96 MiB";
            card(r,VRow+i,item,size+"   ·   "+L("Salt okunur","Read only"));
        }else if(vaultView==VRawHistory){
            auto f=fields(item,'\t');
            card(r,VRow+i,f[0].substr(0,f[0].find('-'))+"   ·   "+vaultSize(f[1]),f[0].substr(f[0].find('-')+1));
        }else if(vaultView==VHistory||vaultView==VCompare){
            int n=int(vaultRows.size())-vaultOffset-i;
            card(r,vaultView==VCompare&&item==vaultId?0:VRow+i,
                to_string(n)+(n==1?L("   Tam","   Full"):L("   Artımlı","   Incremental")),item);
        }else if(vaultView==VMembers||vaultView==VDiff){
            auto parts=fields(item,'\t');
            if(parts.size()!=3){label(r,L("Liste kısaltıldı","List truncated"),17,muted,1);continue;}
            string kind=parts[0]=="first-only"?L("Yalnızca ilk","First only"):
                parts[0]=="second-only"?L("Yalnızca ikinci","Second only"):
                parts[0]=="changed"?L("Değişti","Changed"):"";
            bool fits=vaultPrefix().size()+vaultId.size()+parts[2].size()+22<=512;
            card(r,vaultView==VMembers&&fits?VRow+i:0,parts[2],kind+"   "+vaultSize(parts[1])+
                (fits?"":L("   Yol çok uzun","   Path too long")));
        }else if (vaultView == VArchives || vaultView == VSnapshots)
            card(r, VRow + i, item);
        else if (vaultView == VInspect) {
            auto f = fields(item, '\t');
            if (f.size() == 2) {
                label(r.cell(0, 0, 4, 1), vaultSize(f[0]), 16, muted);
                r.x += r.w / 4;
                r.w -= r.w / 4;
                label(r, f[1], 17, fg);
            }
        } else
            label(r, to_string(int(vaultRows.size()) - vaultOffset - i) + "  ·  " + item, 16, fg,
                  1);
    }
    if (vaultView==VRawSources)
        pager(VGenerations,L("Yedekler","Backups"));
    else if (vaultView == VInspect)
        pager(VExtract, L("Çıkar", "Extract"));
    else if (vaultView == VSnapshots)
        pager(VNew, L("Yeni", "New"));
    else
        pager(VDone, L("Tamam", "Done"));
}
