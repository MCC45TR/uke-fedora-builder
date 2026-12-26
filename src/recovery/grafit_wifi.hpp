// SPDX-License-Identifier: MIT
NetworkRows profiles;
int wifiStep = 0, wifiIndex = 0, wifiField = 0;
array<string, 4> wifiFields;
void wifiClear() {
    profiles.clear();
    wifiFields = {};
    wifiStep = wifiIndex = wifiField = 0;
}
bool wifiBack() {
    if (page != Network || netTab != 6)
        return false;
    if (wifiStep) {
        wifiStep = 0;
        wifiFields = {};
    } else {
        netTab = 0;
        netSend(1);
    }
    return true;
}
void wifiReply(int op, int code, const string &data) {
    if(op!=65)remoteInfo.clear();
    if (code) {
        netMessage = L("İşlem başarısız. Alanları kontrol edin.", "Failed. Check your entries.");
        return;
    }
    profiles = parseRows(data, 3);
    wifiIndex = 0;
    wifiStep = 0;
    wifiFields = {};
    netMessage = op == 65   ? L("Kayıtlı ağlar", "Saved networks")
                 : op == 66 ? L("Bağlandı", "Connected")
                 : op == 67
                     ? L("Ağ silindi", "Network removed")
                     : L("Kaydedildi · Yeniden bağlanınca uygulanır", "Saved · Reconnect to apply");
}
string wifiTitle(int i) {
    return i == 0   ? L("Gizli ağ · SSID", "Hidden SSID")
           : i == 1 ? "IPv4 / CIDR"
           : i == 2 ? L("Ağ geçidi", "Gateway")
           : i == 3 ? "DNS"
                    : L("WPA2 parolası", "WPA2 password");
}
void wifiInput() {
    heading(wifiTitle(wifiField));
    auto r = content();
    int height = hardwareKeyboard ? 0 : min(r.h / 2, u(300)), start = bottom - height - u(6);
    r.h = start - r.y - u(10);
    if (!hardwareKeyboard)
        keyboard(start);
    auto part = [&](int i) { return r.cell(0, i, 1, 4, u(8)); };
    label(part(0),
          wifiField == 4   ? wifiFields[0]
          : wifiField == 1 ? "192.168.1.50/24"
                           : wifiTitle(wifiField),
          22, fg, 1);
    panel(part(1), cell);
    label(part(1), wifiField == 4 ? string(len, '*') : string(pass.data(), len), 21, fg, 1);
    if (wifiField == 4)
        chip(part(2), NetSave,
             netSave ? L("Kaydet · Açık", "Save · On") : L("Kaydet · Kapalı", "Save · Off"),
             netSave);
    chip(part(3), Unlock, wifiField == 4 ? L("Bağlan", "Connect") : L("Tamam", "OK"), true);
}
void wifiSubmit() {
    if (wifiField == 4) {
        string ssid = wifiFields[0];
        if (ssid.empty() || ssid.size() > 32)
            return;
        netSend(66,
                string(netSave ? "1" : "0") + (ssid.size() < 10 ? "0" : "") +
                    to_string(ssid.size()) + ssid,
                true);
        if (page == WifiKey)
            go(Network);
    } else {
        wifiFields[wifiField] = string(pass.data(), len);
        wipe();
        go(Network);
    }
}
void wifiAction(int id) {
    if (page != Network || netBusy)
        return;
    if (id == 640 && netTab == 0) {
        wifiClear();
        netTab = 6;
        netSend(65);
        return;
    }
    if (netTab != 6)
        return;
    if (id == 641) {
        wifiField = 0;
        netSave = false;
        go(WifiKey);
        return;
    }
    if (id == 642 && !wifiFields[0].empty() && wifiFields[0].size() <= 32) {
        wifiField = 4;
        go(WifiKey);
        return;
    }
    if (profiles.empty())
        return;
    if (id == 643 || id == 644) {
        wifiIndex = clamp(wifiIndex + (id == 643 ? -1 : 1), 0, int(profiles.size()) - 1);
        return;
    }
    if (id >= 645 && id <= 647) {
        wifiStep = id - 644;
        return;
    }
    if (id >= 648 && id <= 650 && wifiStep == 3) {
        wifiField = id - 647;
        go(WifiKey);
        return;
    }
    if (id == 651 && touchPress && wifiStep)
        netSend(66 + wifiStep,
                profiles[wifiIndex][0] +
                    (wifiStep == 3 ? "|" + wifiFields[1] + "|" + wifiFields[2] + "|" + wifiFields[3]
                                   : ""));
}
void wifiDraw() {
    label(band(13, 10), netBusy ? L("Bekleyin…", "Please wait…") : netMessage, 18,
          netFailed ? red : mint, 1);
    if (netBusy)
        return;
    auto part = [&](int i) { return band(83, 14).cell(i, 0, 3, 1, u(9)); };
    if (!wifiStep) {
        card(band(24, 18), 641, L("Gizli ağ", "Hidden Wi-Fi"),
             wifiFields[0].empty() ? "SSID · WPA2" : wifiFields[0], artwork::hiddenWifi);
        chip(band(44, 11), 642, L("Parolayla bağlan", "Connect with password"), true);
    }
    if (profiles.empty())
        return;
    auto &row = profiles[wifiIndex];
    card(band(wifiStep ? 24 : 58, 16), 0, row[1],
         to_string(wifiIndex + 1) + " / " + to_string(profiles.size()) + " · " +
             row[0].substr(0, 8),
         artwork::savedWifi);
    if (!wifiStep) {
        chip(band(58, 16).cell(3, 0, 5, 1), 643, "‹");
        chip(band(58, 16).cell(4, 0, 5, 1), 644, "›");
        chip(part(0), 645, L("Unut", "Forget"));
        chip(part(1), 646, "DHCP");
        chip(part(2), 647, "IP / DNS");
    } else {
        if (wifiStep == 3) {
            for (int i = 1; i <= 3; i++)
                chip(band(42 + 12 * (i - 1), 11), 647 + i, wifiTitle(i) + "   " + wifiFields[i]);
        } else
            label(band(47, 20),
                  wifiStep == 1
                      ? L("Kayıtlı ağ silinsin mi?", "Forget saved network?")
                      : L("IP ve DNS otomatik alınsın mı?", "Reset IP and DNS to automatic?"),
                  20, fg, 1);
        chip(part(0), Back, L("Geri", "Back"));
        chip(part(2), 651, L("Onayla", "Confirm"), true);
    }
}
