// SPDX-License-Identifier: MIT
// Broker replies are length framed. Never put a Wi-Fi secret into a Button.
using NetworkRows = vector<vector<string>>;
NetworkRows aps, assets;
vector<string> remoteInfo, netLog;
int netFd = -1, netBusy = 0, netTab = 0, netOffset = 0, netSelected = 0, netChoice = 0,
    netLogOffset = 0;
bool wifiFailed = false;
bool netSave = false, netFailed = false;
string netWire, netMessage, sshPair;
uint64_t downloaded = 0, downloadSize = 0;
static vector<string> fields(const string &line, char delim) {
    vector<string> result;
    size_t begin = 0;
    for (;;) {
        auto pos = line.find(delim, begin);
        result.push_back(line.substr(begin, pos - begin));
        if (pos == string::npos)
            return result;
        begin = pos + 1;
    }
}
static NetworkRows parseRows(const string &data, size_t count) {
    NetworkRows result;
    for (auto &line : fields(data, '\n')) {
        if (line.empty())
            continue;
        auto row = fields(line, '\t');
        if (row.size() == count && result.size() < 64)
            result.push_back(std::move(row));
    }
    return result;
}
static string freqBand(const string &mhz) {
    int v = atoi(mhz.c_str());
    if (v >= 2400 && v < 2500)
        return "2,4 GHz";
    if (v >= 4900 && v < 5925)
        return "5 GHz";
    if (v >= 5925 && v <= 7125)
        return "6 GHz";
    return mhz + " MHz";
}
static bool netPage(Page p) { return p == Network || p == WifiKey || p == NetConfirm; }
bool netMedia = false;
bool transferInfo=false;
void netClear() {
    transferInfo=false;
    vaultClear();
    wizardClear();
    careClear();
    wifiClear();
    vaultShortcut = 0;
    netMedia = false;
    sshPair.clear();
    netFd = -1;
    shellOperation=0; serviceFiles=false; fileResult="idle"; offlineFiles=false; lastServiceResult="idle";
    netBusy = netOffset = netSelected = netChoice = netLogOffset = 0;
    wifiFailed = netSave = netFailed = false;
    downloaded = downloadSize = 0;
    aps.clear();
    assets.clear();
    remoteInfo.clear();
    netLog.clear();
    netMessage.clear();
    netWire.clear();
}
void netExample() {
    aps = parseRows("00:00:00:00:00:01\tStudio\t5180\t94\tWPA2 "
                    "WPA3\t0\t0\n00:00:00:00:00:02\tUke "
                    "Lab\t2437\t82\tWPA2\t1\t1\n00:00:00:00:00:"
                    "03\tAtlas\t5200\t69\tWPA3\t0\t1\n00:00:00:00:00:"
                    "04\tMisafir\t2442\t46\tOPEN\t0\t0",
                    7);
    assets = parseRows("1\tfedora45-kde-plasma-bash-ext4-singb-241226-1100."
                       "zip\t1752790016\tStable\n2\tfedora-rawhide-gnome-zsh-"
                       "ext4-singb-241226-1100.zip\t1949044480\tDev",
                       4);
    netSelected = netBusy = netOffset = 0;
}
void netClosed() {
    endSession();
    notice(L("Ağ oturumu kapandı.", "Network session ended."));
}
void netSend(int op, string_view arg = {}, bool withKey = false) {
    if (netBusy || netFd < 0)
        return;
    size_t size = arg.size() + (withKey ? len : 0);
    if (size > 512)
        return;
    array<unsigned char, 515> frame{};
    frame[0] = op;
    frame[1] = size % 256;
    frame[2] = size / 256;
    if (!arg.empty())
        memcpy(frame.data() + 3, arg.data(), arg.size());
    if (withKey)
        memcpy(frame.data() + 3 + arg.size(), pass.data(), len);
    auto written = send(netFd, frame.data(), size + 3, MSG_NOSIGNAL | MSG_DONTWAIT);
    explicit_bzero(frame.data(), frame.size());
    if (withKey)
        wipe();
    if (written != ssize_t(size + 3)) {
        netClosed();
        return;
    }
    // Mirror the broker's session teardown as soon as the operation starts.
    if (op == 3 || op == 7 || (op > 10 && op!=24 && !(op>=40 && op<=46) && op!=50 && !(op>=53 && op<=59) && !(op>=80 && op<=91) && !(op>=96 && op<=107) && op!=65 && op!=72 && op!=13 && op!=14))
        remoteInfo.clear();
    if (op == 3 || op == 66)
        wifiFailed = false;
    netBusy = op;
    netFailed = false;
    netMessage.clear();
    downloaded = downloadSize = 0;
    dirty = true;
}
void netRead() {
    char buf[8192];
    auto got = recv(netFd, buf, sizeof(buf), MSG_DONTWAIT);
    if (got < 0 && (errno == EAGAIN || errno == EINTR))
        return;
    if (got <= 0) {
        netClosed();
        return;
    }
    if (netBusy == -1) {
        if (got != 1 || buf[0] != 0) {
            netClosed();
            return;
        }
        netBusy = 0;
        if (b && status(b,23)) action(b,102,nullptr,nullptr);
        if(adbStarting){
            adbStarting=false;
            if(!b || action(b,110,nullptr,nullptr)){
                closeAdb();
                toast(L("ADB açılamadı. USB kablosunu ve oturumu denetleyin.","Check the USB cable and login for ADB."));
            }
        }
        dirty = true;
        if(lastServiceResult=="starting")lastServiceResult="completed: ready";
        if (!netTab && !offlineFiles)
            netSend(2);
        if (netTab == 4)
            vaultClear();
        const int shortcut = vaultShortcut;
        vaultShortcut = 0;
        if (netTab == 4 && shortcut)
            vaultAction(shortcut);
        if (netTab == 5 && shortcut == 682) {
            netChoice = 15;
            netSend(15);
        }
        if (netTab == 1) {
            wizardSource = 2;
            netSend(21);
        }
        return;
    }
    netWire.append(buf, got);
    while (netWire.size() >= 3) {
        size_t count = uint8_t(netWire[1]) + 256u * uint8_t(netWire[2]);
        if (netWire.size() < count + 3)
            return;
        int code = uint8_t(netWire[0]), op = netBusy;
        auto data = netWire.substr(3, count);
        netWire.erase(0, count + 3);
        dirty = true;
        if(code==2 && op==24){
            if(shellOperation==op){lastServiceResult="checking "+data;continue;}
            if(data.starts_with("1 ")){int count=0;istringstream input(data.substr(2));if(input>>count&&count>0&&count<1024){onlinePackages=count;onlineProgress=1;}}
            if(data.size()==1&&data[0]>='1'&&data[0]<='5')onlineProgress=data[0]-'0';
            continue;
        }
        if (code == 2 && op == 5) {
            istringstream stream(data);
            stream >> downloaded >> downloadSize;
            continue;
        }
        if (code > 1 || !op) {
            netClosed();
            return;
        }
        netBusy = 0;
        netFailed = code;
        if (op == 2 && b)
            action(b, !code ? (data.empty() ? 89 : 90) :
                   data == "no-radio" ? 91 : data == "unmanaged" ? 92 :
                   data == "not-ready" ? 93 : 94, nullptr, nullptr);
        if (op == 3 || op == 66)
            wifiFailed = code != 0;
        if(op==70||op==71){
            shellOperation=0;
            if(code){lastServiceResult="failed: "+data;continue;}
            offlineFiles=op==71;
            aps.clear();
            lastServiceResult=offlineFiles?"completed: offline":"completed: online";
            if(!offlineFiles)netSend(2);
            continue;
        }
        if(shellOperation==op){
            if(checkOp==op)checkReply(code!=0,data);
            if((op>=10 && op<=14) && !(data=="OK"||data.starts_with("OK\n")))code=1;
            shellOperation=0;
            lastServiceResult=string(code?"failed: ":"completed: ")+(op==3||op==19||op==6 ? (code?data:"ok") : data.substr(0,16000));
            if(op==66 && !code)netSend(1);
            if(op>=9 && op!=19){continue;}
        }
        if (op >= 20 && op <= 39) {
            wizardReply(op, code, data);
            continue;
        }
        if (op >= 40 && op <= 59) {
            vaultReply(op, code, data);
            continue;
        }
        if (op >= 65 && op <= 69) {
            wifiReply(op, code, data);
            continue;
        }
        if (op >= 13 && op <= 16) {
            careReply(code, data);
            continue;
        }
        if (code) {
            if(op==17 || op==18) {
                netMessage=data=="exists"?L("Anahtar mevcut. Oturumluk ekleyin.","Key exists. Use session only."):L("Anahtar eklenemedi.","Key installation failed.");
                continue;
            }
            if (op == 6 || op == 8 || op == 19)
                remoteInfo.clear();
            netMessage =
                data == "no-key" ? L("SSH açık anahtarı eksik.", "Missing SSH public key.")
                : data == "offline" ? L("Önce Wi-Fi bağlantısı kurun.", "Connect to Wi-Fi first.")
                :
                data == "no-radio" ? L("Wi-Fi arayüzü bulunamadı.", "Wi-Fi interface missing.")
                : data == "unmanaged" ? L("NetworkManager Wi-Fi aygıtını yönetmiyor.", "Wi-Fi device unmanaged.")
                : data == "not-ready" ? L("Wi-Fi aygıtı hazır değil.", "Wi-Fi device unavailable.")
                : data == "exists"  ? L("Bu arşiv zaten var.", "Archive already exists.")
                : data == "space" ? L("Pil veya boş alan yetersiz.", "Check charge and free space.")
                : op == 3         ? L("Bağlanamadı. Parolayı kontrol edin.",
                                      "Connection failed. Check the password.")
                : op == 6 || op == 8 || op == 19
                    ? L("SSH başlatılamadı. Wi-Fi ve anahtar izinlerini denetleyin.", "Check Wi-Fi and your SSH key.")
                : op == 4 || op == 5 ? L("GitHub bağlantısı veya doğrulama başarısız.",
                                         "GitHub access or verification failed.")
                                     : L("İşlem tamamlanamadı.", "Operation failed.");
            continue;
        }
        if (op==17 || op==18) {
            netMessage = op==17 ? L("Anahtar bu oturumda geçerli.","Session key installed.") : L("Recovery anahtarı kaydedildi.","Recovery key saved.");
        } else if (op <= 3) {
            aps = parseRows(data, 7);
            netOffset = 0;
            if (op == 3)
                netMessage = L("Bağlandı", "Connected");
        } else if (op == 4) {
            assets = parseRows(data, 4);
            netOffset = 0;
        } else if (op == 5) {
            netMessage = L("SHA-256 doğrulandı", "SHA-256 verified");
            netLog = {data};
        } else if (op == 6 || op == 8 || op == 19) {
            remoteInfo = fields(data, '\t');
            if (remoteInfo.size() != 5)
                remoteInfo.clear();
        } else if (op == 7)
            remoteInfo.clear();
        else {
            netLog = fields(data, '\n');
            if (op >= 10) {
                netFailed = netLog.empty() || netLog.front() != "OK";
                netMessage = netFailed ? L("DNF hata bildirdi.", "DNF reported an error.")
                                       : L("DNF tamamlandı.", "DNF completed.");
                if (!netLog.empty())
                    netLog.erase(netLog.begin());
            }
            netLogOffset = max(0, int(netLog.size()) - 4);
        }
    }
}
void netOpen(int tab) {
    if (!touchPress ||
        (page != Home && page != Chroot && page != Backup && page != Health && page != Usb &&
         page != SectionMenu && page != Manager))
        return;
    if(guest() && tab!=0 && tab!=3){
        notice(L("Kurulum yok. Wi-Fi ve SSH geçici olarak kullanılabilir.","Without Fedora, Wi-Fi and SSH run in RAM."),Home);
        return;
    }
    if (netFd>=0) {
        if(netBusy && netBusy!=1 && netBusy!=2 && netBusy!=-1){
            if(backgroundSafe())go(Network);
            return;
        }
        netTab=tab;
        netOffset=0;
        go(Network);
        if(!netBusy && tab==3 && !remoteInfo.empty()) netSend(8);
        if(!netBusy && tab==0 && aps.empty()) netSend(offlineFiles?70:2);
        if(!netBusy && tab==1 && assets.empty()) netSend(21);
        return;
    }
    if (login && authenticated())
        netClear();
    else
        endSession();
    netMedia = tab == 1 || tab == 4;
    section = array{1, 6, 5, 1, 2, 5}[tab];
    netTab = tab;
    if (b)
        action(b, 50, nullptr, nullptr);
    if (guest()){
        error=action(b,97,nullptr,nullptr);
        if(error) {returnTo=Home;go(Notice);}else netStart();
        return;
    }
    begin(Online, Network);
}
void netStart() {
    go(Network);
    netFd = status(b, 8);
    if (netFd < 0) {
        netClosed();
        return;
    }
    // PID 1 receives the ready byte through the event loop, after service startup.
    netBusy = -1;
}
void netJoin() {
    if (page != WifiKey || netSelected >= int(aps.size()))
        return;
    auto &ap = aps[netSelected];
    if (!len && ap[6] != "1" && ap[4] != "OPEN" && ap[4] != "OWE") {
        error = 1;
        dirty = true;
        return;
    }
    remoteInfo.clear();
    netSend(3, string(netSave ? "1" : "0") + ap[0], true);
    if (netFd >= 0)
        go(Network);
}
void netAction(int id) {
    if (!netPage(page) || netBusy)
        return;
    if (id == NetSave && page == WifiKey) {
        netSave = !netSave;
        return;
    }
    if (page == NetConfirm) {
        if (id != NetApply || !touchPress)
            return;
        int op = netChoice;
        go(Network);
        if (op == 5 && netSelected < int(assets.size()))
            netSend(op, assets[netSelected][0]);
        else if (op == 6 || op == 19 || op == 11 || op == 12)
            netSend(op);
        return;
    }
    if (page != Network)
        return;
    if (id >= NetTab && id < NetTab + 6) {
        if(guest() && id!=NetTab && id!=NetTab+3)return;
        netTab = id - NetTab;
        section = array{1, 6, 5, 1, 2, 5}[netTab];
        netOffset = 0;
        netMessage.clear();
        netFailed = false;
        netLog.clear();
        if (netTab == 0 && aps.empty())
            netSend(2);
        if (netTab == 4)
            vaultClear();
        if (netTab == 1 && wizardSource == 0 && assets.empty())
            netSend(4);
        if (netTab == 3 && !remoteInfo.empty())
            netSend(8);
        return;
    }
    int count = netTab == 0 ? aps.size() : assets.size();
    if (id == NetPrev || id == NetNext) {
        int &pos = netTab == 2 ? netLogOffset : netOffset;
        int end = netTab == 2 ? max(0, int(netLog.size()) - 4) : max(0, (count - 1) / 4 * 4);
        pos = clamp(pos + (id == NetPrev ? -4 : 4), 0, end);
        return;
    }
    if (id == NetRefresh) {
        netSend(netTab == 0 ? 2 : netTab == 1 ? 4 : netTab == 2 ? 9 : 8);
        return;
    }
    if (netTab <= 1 && id >= NetRow && id < NetRow + 4) {
        netSelected = netOffset + id - NetRow;
        if (netSelected >= count)
            return;
        if (!netTab) {
            netSave = false;
            error = 0;
            go(WifiKey);
            return;
        }
        netChoice = 5;
    } else if (netTab == 2 && id == NetCheck) {
        netSend(10);
        return;
    } else if (netTab == 2 && id == NetUpgrade)
        netChoice = 11;
    else if (netTab == 2 && id == NetReinstall)
        netChoice = 12;
    else if (netTab == 3 && id == NetSsh)
        netChoice = 6;
    else if (netTab == 3 && id == NetStop) {
        netSend(7);
        return;
    } else
        return;
    go(NetConfirm);
}

void netDraw() {
    heading(page == NetConfirm ? L("İşlemi onayla", "Confirm action")
                               : netTab == 4 ? L("Yedekleme", "Backup") : netTab == 1 ? L("Sistem arşivleri", "System archives") : (netTab == 2 || netTab == 5) ? L("Onarım", "Repair") : L("Bağlantılar", "Connections"));
    int gap = u(10);
    if (page == NetConfirm) {
        bool password = netChoice == 19, file = netChoice == 5, ssh = netChoice == 6 || password, update = netChoice == 11;
        if (file && netSelected >= int(assets.size()))
            return;
        string title = file     ? L("Sistem arşivini indir", "Download system archive")
                       : password ? L("Parolayla SSH", "SSH with password")
                       : ssh    ? L("Yalnızca SSH anahtarı", "SSH key only")
                       : update ? L("Fedora’yı güncelle", "Update Fedora")
                                : L("Temel paketleri onar", "Repair core packages");
        card(band(2, 21), 0, title,
             file ? assets[netSelected][3] + " · " +
                        readableSize(strtoull(assets[netSelected][2].c_str(), nullptr, 10))
             : ssh ? "OpenSSH · TCP 22"
                   : "Fedora /   ·   CHROOT   ·   DNF5",
             file  ? artwork::imageZip
             : ssh ? artwork::ssh
                   : artwork::dnf,
             true);
        string detail = file ? assets[netSelected][1] + "\n" +
                                   L("SHA-256 doğrulanır. Kurulum yapılmaz.",
                                     "SHA-256 is checked. No installation.") +
                                   "\n/var/lib/uke-recovery/downloads/"
                        : password ? L("Yalnızca güvendiğiniz Wi-Fi ağında açın. Seçili Fedora kullanıcısı 5 dakika boyunca parolayla veya kayıtlı anahtarla bağlanabilir. PC’de sunucu parmak izini doğrulayın.",
                                       "Use trusted Wi-Fi only. The selected Fedora user can sign in with a password or registered key for five minutes. Verify the host fingerprint on the PC.")
                        : ssh && !remoteInfo.empty() ? L("Önce anahtarınızı ekleyin. Mevcut SSH bağlantıları kesilir ve parola girişi kapanır. Anahtar bulunamazsa SSH kapalı kalır.",
                            "Add your key first. All SSH connections will close and password login will stop. SSH stays off if no key is available.")
                        : ssh ? L("Kayıtlı SSH anahtarınızla en fazla 15 dakika bağlanabilirsiniz. "
                                  "Kilitleyince veya ağı durdurunca erişim kapanır.",
                                  "Use a registered SSH key for up to 15 minutes. Locking or stopping "
                                  "the network ends access.")
                        : update
                            ? L("DNF, Fedora kullanıcı alanını günceller. Çekirdek, Recovery "
                                "ve önyükleme paketleri hariç tutulur. İşlem bitene kadar "
                                "cihazı kapatmayın.",
                                "DNF updates Fedora userspace. Kernel, Recovery and boot "
                                "packages are excluded. Keep power on until the job completes.")
                            : L("DNF, bash, coreutils, rpm ve dnf5 paketlerini yeniden kurar. "
                                "İşlem bitene kadar cihazı kapatmayın.",
                                "DNF reinstalls bash, coreutils, rpm and dnf5. Keep power on "
                                "until the job completes.");
        paragraphs(band(28, 43), detail, 19, fg);
        label(band(70, 9),
              L("Onay için cihazın ekranına dokunun.", "Confirm on the built-in touchscreen."), 17,
              muted, 1);
        chip(band(82, 15).cell(0, 0, 2, 1, gap), Back, L("Vazgeç", "Cancel"));
        chip(band(82, 15).cell(1, 0, 2, 1, gap), NetApply,
             file  ? L("İndir", "Download")
             : password ? L("5 dk. aç", "Enable 5 min")
             : ssh ? L("Anahtarla aç", "Use key only")
                   : L("Başlat", "Start"),
             true);
        return;
    }
    string tabs[] = {"Wi-Fi", L("Kurulum", "Setup"), "DNF",
                     "SSH",   L("Yedek", "Backup"),  L("Onar", "Repair")};
    for (int i = 0; i < 6; ++i)
        chip(band(0, 11).cell(i, 0, 6, 1, u(5)), netBusy || (guest() && i!=0 && i!=3) ? 0 : NetTab + i, tabs[i],
             netTab == i || (i == 0 && netTab == 6));
    if (netTab == 1 && netBusy != 5 && netBusy != -1) {
        wizardDraw();
        return;
    }
    if (netTab == 4 && netBusy != -1) {
        vaultDraw();
        return;
    }
    if (netTab == 5 && netBusy != -1) {
        careDraw();
        return;
    }
    if (netTab == 6) {
        wifiDraw();
        return;
    }
    if (netBusy) {
        string task = netBusy == -1 ? L("Ağ hizmetleri başlatılıyor…", "Starting network services…")
                      : netBusy == 3 ? L("Bağlanılıyor…", "Connecting…")
                      : netBusy <= 2 ? L("Ağlar aranıyor…", "Scanning…")
                      : netBusy == 4 ? L("Sürümler alınıyor…", "Fetching releases…")
                      : netBusy == 5 ? (downloadSize && downloaded == downloadSize
                                            ? L("SHA-256 doğrulanıyor…", "Verifying SHA-256…")
                                            : L("Sistem indiriliyor…", "Downloading system…"))
                      : netBusy <= 8 || (netBusy >= 17 && netBusy <= 19) ? L("SSH denetleniyor…", "Checking SSH…")
                                     : L("DNF işlemi sürüyor…", "DNF job running…");
        label(band(28, 14), task, 26, fg, 1);
        if (netBusy == 5) {
            Rect track = band(49, 2);
            panel(track, rule);
            if (downloadSize) {
                track.w = int(double(track.w) * min(1., double(downloaded) / downloadSize));
                if (track.w)
                    panel(track, blue);
            }
            label(band(55, 12), readableSize(downloaded) + " / " + readableSize(downloadSize), 18,
                  muted, 1);
            label(band(76, 10), L("Çıkarsanız indirme durur.", "Leaving cancels the download."), 17,
                  muted, 1);
        }
        if (netBusy >= 10)
            label(band(58, 14),
                  L("İşlem bitene kadar gücü kesmeyin.", "Keep power on until the job completes."),
                  18, red, 1);
        return;
    }
    auto nav = [&](int total) {
        int offset = netTab == 2 ? netLogOffset : netOffset;
        auto area = band(87, 12);
        chip(area.cell(0, 0, 3, 1, gap), offset ? NetPrev : 0, L("Önceki", "Previous"));
        chip(area.cell(1, 0, 3, 1, gap), NetRefresh,
             netTab ? L("Yenile", "Refresh") : L("Tara", "Scan"), true);
        chip(area.cell(2, 0, 3, 1, gap), offset + 4 < total ? NetNext : 0, L("Sonraki", "Next"));
    };
    string summary = netMessage;
    if (netTab <= 1) {
        auto &rows = netTab ? assets : aps;
        if (summary.empty())
            summary = netTab ? "MCC45TR / uke-linux   ·   SHA-256"
                             : to_string(rows.size()) + L(" ağ   ·   Bağlanmak için bir ağ seçin",
                                                          " networks   ·   Select an access point");
        if (rows.empty())
            label(band(35, 16),
                  netTab ? L("Uygun arşiv bulunamadı.", "No eligible archives.")
                         : L("Ağ bulunamadı. Yeniden tarayın.", "No networks found. Scan again."),
                  19, muted, 1);
        for (int i = 0; i < 4 && netOffset + i < int(rows.size()); i++) {
            auto &a = rows[netOffset + i];
            auto r = band(23, 61).cell(0, i, 1, 4, gap);
            if (netTab)
                card(r, NetRow + i, a[1],
                     readableSize(strtoull(a[2].c_str(), nullptr, 10)) + "   ·   " + a[3],
                     artwork::imageZip);
            else {
                bool active = a[5] == "1";
                panel(r, active ? mix(cell, blue, 28) : cell);
                auto row = r.pad(u(16), r.h / 8);
                int side = min(row.h, u(46)), strength = atoi(a[3].c_str());
                for (int j = 0; j < 4; j++) {
                    int h = side * (j + 1) / 5;
                    p.box(row.x + j * side / 5, row.y + (row.h + side) / 2 - h, max(1, side / 7), h,
                          strength > j * 25 ? blue : rule);
                }
                row.x += side + u(10);
                row.w -= side + u(10);
                Rect main = row;
                main.w = row.w * 71 / 100;
                label(main.cell(0, 0, 1, 2), a[1], 21, active ? blue : fg);
                label(main.cell(0, 1, 1, 2),
                      a[4] + (active        ? L("   ·   Bağlı", "   ·   Connected")
                              : a[6] == "1" ? L("   ·   Kayıtlı", "   ·   Saved")
                                            : ""),
                      17, active ? mint : muted);
                Rect sideBar{main.x + main.w, row.y, row.w - main.w, row.h};
                label(sideBar.cell(0, 0, 1, 2), freqBand(a[2]), 19, fg, 2);
                label(sideBar.cell(0, 1, 1, 2), a[3] + "%", 17, muted, 2);
                hit(r, NetRow + i);
            }
        }
        if (netTab && netMessage.size() && !netFailed && !netLog.empty())
            summary += "   ·   " + netLog[0];
        nav(rows.size());
    } else if (netTab == 2) {
        if (summary.empty())
            summary = L("Fedora   /   ·   Yazılabilir CHROOT", "Fedora   /   ·   Writable CHROOT");
        string actions[] = {L("Denetle", "Check"), L("Güncelle", "Update"), L("Onar", "Repair")};
        for (int i = 0; i < 3; i++)
            chip(band(24, 13).cell(i, 0, 3, 1, gap), NetCheck + i, actions[i], i == 1);
        auto a = band(40, 44);
        panel(a, cell);
        a = a.pad(u(16), u(8));
        if (netLog.empty())
            paragraphs(a,
                       L("Paket veritabanını denetleyin, Fedora’yı güncelleyin veya temel "
                         "paketleri yeniden kurun. Son DNF günlüğü için Yenile’ye dokunun.",
                         "Check the package database, update Fedora or reinstall core "
                         "packages. Refresh to view the latest DNF log."),
                       18, muted);
        else
            for (int i = 0; i < 4 && i + netLogOffset < int(netLog.size()); i++)
                label(a.cell(0, i, 1, 4), netLog[i + netLogOffset], 16, fg);
        nav(netLog.size());
    } else if (netTab==3 && serialLive && (sshPair=usbQuery(9)).starts_with("SHA256:")) {
        label(band(23,12),L("PC anahtarını karşılaştırın","Compare the PC fingerprint"),22,fg,1);
        label(band(36,10),sshPair.substr(0,25),19,blue,1);
        label(band(46,10),sshPair.substr(25),19,blue,1);
        label(band(60,10),L("Yalnızca Recovery erişimi","Recovery login only"),17,muted,1);
        Rect r=band(75,18);
        chip(r.cell(0,0,3,1,gap),730,L("Reddet","Reject"));
        chip(r.cell(1,0,3,1,gap),731,L("Bu oturum","Session only"),true);
        if(!guest())chip(r.cell(2,0,3,1,gap),732,L("Kaydet","Save"));
    } else if (remoteInfo.size() == 5) {
        auto &a = remoteInfo;
        const bool password = a[0]=="1";
        summary = password ? L("Parola ve anahtar · 5 dk.", "Password and key · 5 min")
                           : L("Yalnızca anahtar · 15 dk.", "Keys only · 15 min");
        bool lan=transferInfo&&!guest();
        card(band(24,20),guest()?0:3171,(lan?"sftp -P ":"ssh -p ")+a[3]+" "+a[1]+"@"+a[2],
             guest()?string("TCP 22 · Ed25519"):lan?L("Dosya aktarımı · SSH’a dön","File transfer · Back to SSH"):
             L("SFTP ve devam ettirme için dokunun","Tap for SFTP and resume"),artwork::ssh,true);
        paragraphs(band(48, 27),
                   (lan?L("Anahtarı doğrulayın · reget / reput","Verify host key · reget / reput"):L("Sunucu anahtarını PC’de doğrulayın.", "Verify this host key on your PC.")) +
                       "\n" + a[4],
                   17, fg);
        if (password)
            chip(band(82,15).cell(0,0,2,1,gap),NetSsh,L("Yalnızca anahtar","Keys only"));
        else
            chip(band(82, 15).cell(0, 0, 2, 1, gap), NetRefresh, L("Denetle", "Check"));
        chip(band(82, 15).cell(1, 0, 2, 1, gap), NetStop, L("SSH’ı kapat", "Stop SSH"), true);
    } else {
        if (summary.empty())
            summary = L("Yerel ağ   ·   OpenSSH", "Local network   ·   OpenSSH");
        card(band(26, 24), 0, L("PC’den bağlan", "Connect from PC"),
             L("Wi-Fi üzerinden SSH", "SSH over Wi-Fi"), artwork::ssh);
        paragraphs(band(55, 22),
                   guest()?L("Geçici recovery hesabına parola atayın. Dosyalar ve anahtarlar ağ durunca silinir.","Set a password for recovery. Files and keys disappear when networking stops."):
                   L("Fedora parolanızla bağlanın veya seri kabuktan ssh-key ile Ed25519 açık anahtarı ekleyin.",
                     "Sign in with your Fedora password or send an Ed25519 public key with ssh-key over serial."),
                   18, muted);
        chip(band(82,15).cell(0,0,2,1,gap),733,guest()?L("SSH parolası ata","Set SSH password"):L("Parola · 5 dk.","Password · 5 min"));
        chip(band(82,15).cell(1,0,2,1,gap),NetSsh,L("Yalnızca anahtar","Keys only"),true);
    }
    if (netTab == 0)
        chip(band(12, 10).cell(1,0,3,1,u(6)),637,L("Ağı durdur","Stop network"));
    if (netTab == 0 && !guest())
        chip(band(12, 10).cell(2, 0, 3, 1), 640, L("Gelişmiş", "Advanced"));
    label(netTab == 0 ? band(12, 10).cell(0, 0, 3, 1) : band(12, 10), summary, 17,
          netFailed ? red : mint, 1);
}
