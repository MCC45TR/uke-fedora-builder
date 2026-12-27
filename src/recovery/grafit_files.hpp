// SPDX-License-Identifier: MIT
// Relative paths are resolved and revalidated by the authenticated file worker.
struct Item {
    bool dir = false;
    string name, bytes, mode, uid, gid;
    int64_t modified=0;
};
vector<Item> items;
Item chosen{};
string folder = "home", clip, jobPath, phase;
int fileOffset = 0, operation = 0, modeBits = 0;
bool cutting = false, cancelling = false;
set<string> picked;
uint64_t doneBytes = 0, allBytes = 0;
string quantity(uint64_t n) {
    const char *units[] = {" B", " KiB", " MiB", " GiB", " TiB"};
    int i = 0;
    double f = n;
    while (f >= 1024 && i < 4) {
        f /= 1024;
        i++;
    }
    char s[64];
    snprintf(s, sizeof s, i ? "%.1f%s" : "%.0f%s", f, units[i]);
    return s;
}
string pathName() { return folder + "/" + chosen.name; }
#include "grafit_browser.hpp"
void forgetFiles() {
    resetPanes();fileQueue=false;paused=false;queueName.clear();
    closeMenu();imageMount=false;unfiltered.clear();peers.clear();query.clear();
    items.clear();
    picked.clear();
    chosen = {};
    fileOffset = 0;
    folder = "home";
    clip.clear();
    jobPath.clear();
    info.clear();
    diag = {};
}
void notice(string why, Page from = Home) {
    info = std::move(why);
    returnTo = from;
    error = 0;
    go(Notice);
}
bool fileOp(int op, const string &src, const string &dst = "", string *data = nullptr) {
    vector<char> result(data ? 262145 : 1, 0);
    int rc = b ? files(b, op, src.c_str(), dst.c_str(), result.data(), result.size()) : EACCES;
    if (!rc) {
        if (data)
            *data = result.data();
        return true;
    }
    if (netFd>=0 && !status(b,23)) {
        notice(L("Dosya hizmeti kapandı. Ağ çalışmaya devam ediyor.","File service stopped. Networking is still active.")); return false;
    }
    if (netFd<0 && !authenticated()) {
        endSession();
        notice(L("Oturum kapandı. Yeniden giriş yap.", "Session closed. Sign in again."));
        return false;
    }
    string why;
    switch (rc) {
    case ENOENT:
    case ENODEV:
    case ENXIO:
        why = L("Kaynak veya bağlı USB bellek bulunamadı.", "Source or mounted USB drive missing.");
        break;
    case ENOSPC:
        why = L("Hedefte yeterli boş alan yok.", "Insufficient free space.");
        break;
    case EEXIST:
        why = L("Bu ad zaten var. Başka bir ad seç.", "Name already exists. Choose a new name.");
        break;
    case ECANCELED:
        why = L("Aktarım iptal edildi.", "Transfer cancelled.");
        break;
    case EXDEV:
        why = L("Ayrı diske taşımak için önce kopyala.", "Copy first when moving across disks.");
        break;
    case EROFS:
    case EACCES:
    case EPERM:
        why = L("Konum salt okunur veya izin yok.", "Read-only location or access denied.");
        break;
    case ENOTEMPTY:
        why = L("Yalnızca boş klasörler silinebilir.", "Only empty folders can be deleted.");
        break;
    case ESTALE:
        why = L("Dosya değişti. Yeniden seç.", "File changed. Select it again.");
        break;
    default:
        why = L("İşlem tamamlanamadı", "Operation failed") + " · " + to_string(rc);
    }
    if (op == 9 && rc == EBADMSG) {
        showQR(3, Home);
        return false;
    }
    notice(why, fileQueue&&op!=9?Manager:op == 11 ? Diagnostics : Home);
    return false;
}
void loadDir(string path, bool backup = false) {
    string data;
    if (!fileOp(0, path, "", &data))
        return;
    istringstream input(data);
    string line;
    fileOffset = 0;
    peers.clear();
    if(!backup && path.find('/')!=string::npos) {
        auto up=path.substr(0,path.rfind('/'));
        if(up==folder)for(auto &it:items){if(it.dir)peers.push_back(it.name);}
        else if(viewMode==2){
            string peerRows;
            if(!fileOp(0,up,"",&peerRows))return;
            istringstream rows(peerRows);
            for(string s;getline(rows,s);)
                if(s.starts_with("D\t")&&(!hidden||!s.starts_with("D\t.")))peers.push_back(s.substr(2,s.find('\t',2)-2));
        }
    }
    folder = std::move(path);
    selecting=false;marked.clear();
    query.clear();chosen={};closeMenu();
    items.clear();
    while (getline(input, line)) {
        istringstream row(line);
        string kind;
        Item item;
        if (!getline(row, kind, '\t') || !getline(row, item.name, '\t') ||
            !getline(row, item.bytes, '\t') || !getline(row, item.mode, '\t') ||
            !getline(row, item.uid, '\t') || !getline(row, item.gid, '\t') || item.name.empty())
            continue;
        row >> item.modified;
        if (backup && item.name.front() == '.')
            continue;
        item.dir = kind == "D";
        items.push_back(std::move(item));
    }
    if(!backup){unfiltered=items;arrange();}
    go(backup ? Backup : Manager);
}
void fileDraw() {
    if(page==Manager){browserDraw();return;}
    bool backup = page == Backup;
    heading(backup ? L("USB’ye dosya kopyala", "Copy files to USB") : L("Dosyalar", "Files"));
    auto a = content();
    int h = min(a.h / 9, u(55)), gap = u(11);
    Rect nav{a.x, a.y, a.w, h}, footbar{a.x, a.y + a.h - h, a.w, h};
    auto part = [&](int i) { return nav.cell(i, 0, backup ? 3 : 4, 1, gap); };
    if (backup) {
        label(part(0), "1 / 3   ·   " + L("Kaynak", "Source"), 20, fg);
        label(part(1), to_string(picked.size()) + L(" seçili", " selected"), 18, blue, 1);
        chip(part(2), SelectAll, L("Tümünü seç", "Select all"));
    } else {
        chip(part(0), FileHome, L("Ev klasörü", "Home folder"), folder.starts_with("home"));
        chip(part(1), FileUsb, L("USB bellek", "USB drive"), folder.starts_with("usb"));
        chip(part(2), FileNew, L("+ Yeni klasör", "+ New folder"));
        chip(part(3), VaultArchives, L("Arşivler", "Archives"));
    }
    Rect parent{a.x, a.y + h, a.w, h};
    label(parent, (folder.find('/') != string::npos ? "↑   " : "") + folder, 18, muted);
    if (!backup)
        hit(parent, FileParent);
    int nx = vertical ? 2 : 3;
    Rect grid{a.x, a.y + h * 2, a.w, a.h - 3 * h - gap * 2};
    int rows = vertical ? 4 : 3;
    for (int i = 0; i < rows * nx && i + fileOffset < int(items.size()); i++) {
        auto &item = items[i + fileOffset];
        auto r = grid.cell(i % nx, i / nx, nx, rows, gap);
        bool sel = backup && picked.count(item.name);
        panel(r, sel ? mix(cell, blue, 53) : cell);
        auto in = r.pad(u(14), u(4));
        auto top = in.cell(0, 0, 1, 3);
        int x = top.x + u(10), y = top.y + top.h / 2, z = min(u(8), top.h / 3);
        if (item.dir)
            p.icon(x, y, z, 19, blue);
        else
            p.rounded({x - z, y - z / 2, z * 2, z + z / 2}, z / 4, blue);
        label(top, backup ? (sel ? "✓" : "□") : "›", 21, blue, 2);
        label(in.cell(0, 1, 1, 3), item.name, 19, fg);
        label(in.cell(0, 2, 1, 3),
              (item.dir ? L("Klasör", "Folder")
                        : quantity(strtoull(item.bytes.c_str(), nullptr, 10))) +
                  "   ·   " + item.mode,
              16, muted);
        hit(r, EntryFirst + i);
    }
    if (items.empty())
        label(grid, L("Klasör boş", "Empty folder"), 20, muted, 1);
    auto f = [&](int i) { return footbar.cell(i, 0, 4, 1, gap); };
    if (fileOffset)
        chip(f(0), FilePrev, "‹");
    if (fileOffset + nx * rows < int(items.size()))
        chip(f(1), FileNext, "›");
    if (backup) {
        chip(f(2), 548, L("USB + ağ", "USB + network"));
        if (!picked.empty())
            chip(f(3), FileTarget, L("Hedef seç", "Target"), true);
    } else {
        if (!clip.empty())
            chip(f(2), FilePaste, L("Yapıştır", "Paste"), true);
        chip(f(3), ToolFirst + 2, L("Yedekle", "Backup"));
    }
}
string editTitle() {
    if(operation==25)return L("Alan kullanımı","Storage usage");
    if(operation==26)return L("Yinelenen dosyalar","Duplicate files");
    if(operation==27)return "SHA-256";
    if(operation==28)return L("Adrese git · home / usb","Go to path · home / usb");
    if(operation==29)return L("Özellikler","Properties");
    if(operation==16)return L("Klasörde ara","Search folder");
    if(operation==17)return L("Dosyayı şifrele","Encrypt file");
    if(operation==18)return L("Şifreyi çöz","Decrypt file");
    if(operation==20)return L("Çıkarma klasörü","Extraction folder");
    if(operation==21)return L("ZIP oluştur","Create ZIP");
    if(operation==23)return L("Bölüme yaz","Write image");
    return operation == 4 ? L("Klasör oluştur", "Create folder") : L("Yeniden adlandır", "Rename");
}
string octal() {
    char s[8];
    snprintf(s, sizeof s, "%03o", modeBits & 0777);
    return s;
}
void detailsDraw() {
    string names[] = {
        L("Kopyala", "Copy"),        L("Taşı", "Move"),          L("Yeniden adlandır", "Rename"),
        L("İzinler", "Permissions"), L("Sahiplik", "Ownership"), L("Sil", "Delete")};
    heading(page == Details  ? L("Dosya bilgisi", "File details")
            : page == Modes  ? names[3]
            : page == Target ? "2 / 3   ·   USB"
                             : L("İşlemi onayla", "Confirm operation"));
    auto a = content();
    auto band = [&](int y, int h) { return Rect{a.x, a.y + a.h * y / 100, a.w, a.h * h / 100}; };
    card(band(0, 16), 0,
         operation==30 ? to_string(taskCount)+L(" öğe"," items") : page == Target ? jobPath
         : operation == 1 || operation == 8 ? clip
                                            : chosen.name,
         operation==30?batch.substr(0,batch.find('\n')):page == Target ? info : folder);
    if (page == Details) {
        int nx = vertical ? 2 : 3;
        for (int i = 0; i < 6; i++) {
            auto r = band(20, 58).cell(i % nx, i / nx, nx, 6 / nx, u(12));
            panel(r, i == 5 ? mix(cell, red, 34) : cell);
            p.icon(r.x + r.w / 2, r.y + r.h / 3, min(r.h / 8, u(15)),
                   array{15, 10, 16, 5, 17, 18}[i], i == 5 ? red : blue);
            label(r.cell(0, 1, 1, 2), names[i], 20, i == 5 ? red : fg, 1);
            hit(r, DetailFirst + i);
        }
        if (chosen.dir)
            chip(band(83, 12), FileEnter, L("Klasörü aç", "Open folder"), true);
    } else if (page == Modes) {
        string fields[] = {"",
                           L("Oku", "Read"),
                           L("Yaz", "Write"),
                           L("Çalıştır", "Execute"),
                           L("Sahip", "Owner"),
                           L("Grup", "Group"),
                           L("Diğer", "Other")};
        Rect grid = band(20, 53);
        for (int j = 0; j < 4; j++)
            for (int i = 0; i < 4; i++) {
                auto r = grid.cell(i, j, 4, 4, u(8));
                if (!i || !j)
                    label(r, j ? fields[j + 3] : !i ? octal() : fields[i], 19, muted, 1);
                else {
                    int bit = 8 - ((j - 1) * 3 + i - 1);
                    bool on = modeBits & (1 << bit);
                    chip(r, ModeFirst + bit, on ? "✓" : "−", on);
                }
            }
        chip(band(80, 12), FileApply, L("İzinleri kaydet", "Save permissions"), true);
    } else {
        string warning =
            operation==30 ? L("Kopyala ve doğrula","Copy and verify")+"   →   "+jobPath :
            page == Target ? L("Seçilen dosyalar USB’ye kopyalanıp doğrulanacak.",
                               "Selected files will be copied to USB and verified.")
            : operation == 6
                ? L("Grubu kendi birincil grubuna döndür", "Restore your primary group") +
                      "   ·   UID " + chosen.uid + " / GID " + chosen.gid
            : operation == 3
                ? L("Kalıcı olarak silinecek. Bu işlem geri alınamaz.",
                    "Permanently delete this item? This cannot be undone.")
                : (cutting ? L("Şuraya taşı", "Move to") : L("Şuraya kopyala", "Copy to")) +
                      "   ·   " + folder;
        label(band(24, 18), warning, 20, operation == 3 ? red : fg, 1);
        if(operation==30)label(band(40,12),L("Hata olursa sıra durur. Biten kopyalar korunur.","Stops on error. Completed copies are retained."),17,muted,1);
        if (operation == 6)
            label(band(40, 10), L("Kullanıcı kimliği korunur.", "Owner ID is preserved."), 17,
                  muted, 1);
        chip(band(62, 13), FileApply,
             page == Target ? L("Yedeklemeyi başlat", "Start backup") : L("Tamam", "OK"), true);
        chip(band(79, 13), Back, L("Vazgeç", "Cancel"));
    }
}
void progressDraw() {
    heading(fileQueue?L("Kopyalama kuyruğu","Copy queue")+"   "+to_string(finished)+" / "+to_string(taskCount):
            operation==41?L("ext4 hazırlanıyor","Formatting ext4"):
            operation==23?L("İmaj yazılıyor","Writing image"):operation==24?L("Kurulum hazırlanıyor","Preparing installation"):
            operation>=16?editTitle():operation == 7 ? L("USB yedekleme", "USB backup") : L("Dosya kopyalama", "File copy"));
    auto a = content();
    card(a.cell(0, 0, 1, 3), 0,
         cancelling          ? L("Durduruluyor", "Stopping")
         : paused ? L("Duraklatıldı","Paused")
         : !fileQueue&&operation>=16 ? L("İşleniyor","Processing")
         : phase == "verify" ? L("Doğrulanıyor", "Verifying")
                             : L("Kopyalanıyor", "Copying"),
         fileQueue&&!queueName.empty()?queueName:jobPath, operation == 7 ? artwork::usbBackup : artwork::copyFiles);
    auto t = a.cell(0, 1, 1, 3);
    label(t, quantity(doneBytes) + " / " + quantity(allBytes), 24, fg, 1);
    int y = t.y + t.h * 4 / 5;
    p.rounded({a.x, y, a.w, u(9)}, u(4), rule);
    if (allBytes)
        p.rounded({a.x, y, int(a.w * min(1., double(doneBytes) / allBytes)), u(9)}, u(4), blue);
    if(fileQueue){
        auto r=a.cell(0,2,1,3);
        label(r.cell(0,0,1,2),paused?L("Ekran kilitlenirse sıra iptal edilir.","Locking cancels the paused queue."):jobPath,17,muted,1);
        chip(r.cell(0,1,2,2,u(8)),QueuePause,paused?L("Sürdür","Resume"):L("Duraklat","Pause"));
        chip(r.cell(1,1,2,2,u(8)),QueueBackground,L("Dosyalara dön","Browse files"));
    }
    if(operation==30)chip({a.x+a.w*3/4,a.y+a.h/3,a.w/4,a.h/7},CancelCopy,L("Durdur","Stop"));
    if(operation>=25&&operation<=27)chip(a.cell(0,5,1,6),CancelCopy,L("Durdur","Stop"));
}
void progress() {
    if(operation==41){diskFormatProgress();return;}
    string result;
    if(operation==23||operation==24){
        if(!fileMedia(4,result))return;
        dirty=true;
        if(result.starts_with("done ")){
            if(operation==24){
                if(fileMedia(7,result)){forgetFiles();zipCheck(false);}
            }else{
                info=L("USB bölümü yazıldı ve doğrulandı","USB partition written and verified")+" · SHA256 "+result.substr(5);
                notice(info,Manager);
            }
        }else{
            istringstream s(result);
            s>>phase>>doneBytes>>allBytes;
            phase=operation==23&&doneBytes>allBytes/2?"verify":"copy";
        }
        return;
    }
    if (!fileOp(9, "", "", &result)){
        fileQueue=false;paused=false;
        return;
    }
    istringstream input(result);
    if (!(input >> phase >> doneBytes >> allBytes)) {
        fileQueue=false;paused=false;
        notice(L("Aktarım durumu alınamadı.", "Transfer state unavailable."));
        return;
    }
    dirty = true;
    if(fileQueue){
        if(input>>finished>>taskCount){
            string ignored;getline(input,ignored);
            getline(input,queueName);
        }
        if(phase!="done")return;
        fileQueue=false;paused=false;batch.clear();queueName.clear();clip.clear();
        if(operation==30||page!=Transfer){
            auto current=folder;
            if(viewMode==3&&otherPath==jobPath){
                activatePane();current=folder;
            }
            loadDir(current);
            if(page==Manager)notice(L("Kopyalandı ve doğrulandı","Copied and verified")+"   ·   "+to_string(taskCount),Manager);
            return;
        }
    }
    if (phase == "done") {
        if(operation==19||operation>=25){
            go(Manager);
            previewData=result.substr(result.find('\n')+1);
            previewLine=0;overlay=operation==19?Overlay::Preview:Overlay::Report;return;
        }
        if(operation>=17){loadDir(folder);return;}
        clip.clear();
        picked.clear();
        notice(L("Kopyalandı ve doğrulandı", "Copied and verified") + "   ·   " + jobPath);
    }
}
void fileCommit() {
    if (page == EditName) {
        if(operation==23){
            if(!touchPress||Clock::now()<writeAfter||string_view(pass.data(),len)!="WRITE"){
                wipe();error=1;dirty=true;return;
            }
            wipe();string text;
            if(fileMedia(3,text)){
                jobPath=chosen.name;phase="copy";doneBytes=allBytes=0;go(Transfer);
            }
            return;
        }
        if(filePassword()){
            if(len<8||len>128){wipe();error=1;dirty=true;return;}
            string dest=pathName();
            if(operation==17)dest+=".ukeenc";
            else dest=dest.substr(0,dest.size()-7)+".decrypted";
            dest+='\n';dest.append(pass.data(),len);wipe();
            launchFile(operation,dest);
            explicit_bzero(dest.data(),dest.size());return;
        }
        string name(pass.data(), len);
        if(operation==28){
            if(name.ends_with("/"))name.pop_back();
            if(name!="home"&&name!="usb"&&!name.starts_with("home/")&&!name.starts_with("usb/")){
                error=1;dirty=true;return;
            }
            loadDir(name);return;
        }
        if(operation==16){marked.clear();query=name;arrange();go(Manager);return;}
        if (name.empty() || name == "." || name == ".." || name.find('/') != string::npos) {
            error = 1;
            dirty = true;
            return;
        }
        string path = folder + "/" + name;
        if(operation==20||operation==21){launchFile(operation,path);return;}
        if (!fileOp(operation, operation == 4 ? path : pathName(), operation == 4 ? "" : path))
            return;
    } else if (operation == 7 || operation == 1 || operation==30) {
        string input = operation==30?batch:clip;
        if (operation == 7) {
            input.clear();
            for (auto &k : picked)
                input += (input.empty() ? "" : "\n") + string("home/") + k;
        }
        if (fileOp(operation, input, jobPath)) {
            fileQueue=(operation==1||operation==30)&&netFd<0;
            if(operation==1)taskCount=1;
            queueName.clear();finished=0;paused=false;
            doneBytes = allBytes = 0;
            phase = "copy";
            cancelling = false;
            go(Transfer);
        }
        return;
    } else if (operation == 8) {
        // Rename is synchronous. Publish the moving state before waiting for the worker.
        moving = true;
        draw();
        moving = false;
        dirty = true;
        if (!fileOp(2, clip, jobPath))
            return;
        clip.clear();
    } else if (!fileOp(operation, pathName(), operation == 5 ? octal() : ""))
        return;
    loadDir(folder);
}
void filePress(int id) {
    if(browserPress(id))return;
    if (id >= EntryFirst && id < EntryFirst + 12) {
        int i = id - EntryFirst + fileOffset;
        if (i >= int(items.size()))
            return;
        chosen = items[i];
        if(!fileQueue)operation = 0;
        if (page == Backup) {
            if (!picked.erase(chosen.name))
                picked.insert(chosen.name);
        } else if(selecting){
            if(!marked.erase(chosen.name)&&marked.size()<128)marked.insert(chosen.name);
        } else showFile();
    } else if (id >= DetailFirst && id < DetailFirst + 6) {
        operation = array{1, 8, 2, 5, 6, 3}[id - DetailFirst];
        if (operation == 1 || operation == 8) {
            batch.clear();
            clip = pathName();
            cutting = operation == 8;
            go(Manager);
        } else if (operation == 2) {
            go(EditName);
            append(chosen.name);
        } else if (operation == 5) {
            modeBits = strtoul(chosen.mode.c_str(), nullptr, 8) & 0777;
            go(Modes);
        } else
            go(FileConfirm);
    } else if (id >= ModeFirst && id < ModeFirst + 9)
        modeBits ^= 1 << (id - ModeFirst);
    else
        switch (id) {
        case FileHome:
            loadDir("home");
            break;
        case FileUsb:
            loadDir("usb");
            break;
        case FileNew:
            operation = 4;
            go(EditName);
            break;
        case FileEnter:
            loadDir(pathName());
            break;
        case FileParent:
            if (folder.find('/') != string::npos) {
                loadDir(folder.substr(0, folder.rfind('/')));
            }
            break;
        case FilePrev:
            fileOffset = max(0, fileOffset - (page==Backup?(vertical?8:9):capacity));
            break;
        case FileNext:
            if(fileOffset+(page==Backup?(vertical?8:9):capacity)<int(items.size()))
                fileOffset += page==Backup?(vertical?8:9):capacity;
            break;
        case FilePaste:
            if(!batch.empty()){confirmBatch(folder);break;}
            operation = cutting ? 8 : 1;
            jobPath = folder + clip.substr(clip.rfind('/'));
            go(FileConfirm);
            break;
        case SelectAll:
            if (items.size() == picked.size())
                picked.clear();
            else
                for (auto &i : items)
                    picked.insert(i.name);
            break;
        case FileTarget: {
            string freeBytes;
            if (!fileOp(8, "usb", "", &freeBytes))
                break;
            info = quantity(strtoull(freeBytes.c_str(), nullptr, 10)) + L(" boş", " free");
            jobPath = "usb/Uke-" + to_string(time(nullptr));
            operation = 7;
            go(Target);
            break;
        }
        case FileApply:
            fileCommit();
            break;
        case CancelCopy:
            if (operation!=23&&operation!=24&&operation!=41&&fileOp(10, "")){
                cancelling = true;paused=false;
            }
            break;
        }
}
