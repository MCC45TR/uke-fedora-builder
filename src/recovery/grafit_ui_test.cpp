// SPDX-License-Identifier: MIT
#define GRAFIT_UI_TEST
#include "ui.cpp"
struct Backend {
    int fd = -1;
    int ramFd = -1, closed = 0;
    bool waiting=false, online=false, remember=false;
    bool parallel = false, touched = false, auth = false, guest = false;
    int actions = 0, op = -1;
    string a, c;
};
extern "C" int files(Backend *b, int op, const char *a, const char *c, char *out, size_t cap) {
    assert(b->auth && b->touched);
    b->op = op;
    b->a = a;
    b->c = c;
    if (op == 0)
        snprintf(out, cap,
                 "D\tDocs\t4096\t755\t1000\t1000\t1\nF\tNot."
                 "txt\t123\t640\t1000\t1000\t2\nF\t."
                 "secret\t1\t600\t1000\t1000\t3\n");
    if (op == 16)snprintf(out,cap,"first line\nsecond line");
    if (op == 8)
        snprintf(out, cap, "100000000");
    if (op == 9)
        snprintf(out, cap, "done\t123\t123");
    return 0;
}
extern "C" int status(Backend *b, int i) {
    if(i==35)return b->ramFd>=0?b->ramFd:b->fd;
    if(i==33)return b->remember;
    if(i==28)return b->waiting;
    if(i==19 || i==6)return b->online;
    if(i==23)return b->parallel;
    if(i==21)return b->guest;
    return i == 8 && b->fd >= 0 ? b->fd : i == 12 ? b->auth : 0;
}
extern "C" int action(Backend *b, int i, const char *name, const char *pass) {
    if(i==109){++b->closed;return 0;}
    if(i==Shell && !pass){
        assert(b->touched && (b->parallel || b->auth || b->online) && !name);
        b->op=i;return 0;
    }
    if(i==108){assert(b->touched && b->remember && !pass && !name); b->auth=true;return 0;}
    if(i==107){assert(b->touched && string_view(name)=="ada" && string_view(pass)=="test-1234567"); b->op=107;return 0;}
    if(i==103 || i==104){assert(!pass);b->op=i;return b->auth?0:13;}
    if(i==105 || i==106) {
        assert(b->auth && b->touched && !pass);
        b->op=i==105?80:82;
        if(i==105)b->auth=false;
        return 0;
    }
    if(i==96){assert(b->touched);b->op=i;return 0;}
    if(i==110){
        assert(b->touched && (b->auth||b->parallel));
        if(!b->parallel){b->parallel=true;b->auth=false;b->op=110;}
        else b->op=80;
        return 0;
    }
    if(i==102){assert(b->parallel);return 0;}
    if(i==111){b->op=111;return 0;}
    if(b->parallel && !pass && (i==12||i==59||i==81||i==83||i==84)){b->op=i;return 0;}
    if(i==97){assert(b->guest && b->touched);return 0;}
    if (i == 95) { b->op=i; return 0; }
    if (i == 50)
        b->touched = true;
    else if (i == 53) {
        b->auth = false;
        b->touched = false;
    } else if (i == 71 || i == 65 || i == 55 || i == 54) {
        assert(b->touched);
        b->auth = false;
        b->op = i;
    } else if (i == 58) {
        assert(b->touched);
        b->actions++;
        if (string(pass) != "demo")
            return 1;
        b->auth = true;
    } else if (i >= 80 && i <= 84) {
        assert(b->touched);
        if (!b->auth && (!pass || string(pass) != "demo"))
            return 1;
        b->op = i;
        b->auth = false;
    } else if (i == 77) {
        assert(b->touched);
        b->auth = true;
    } else if (i >= 89 && i <= 94) {
        assert(b->fd >= 0);
    } else if (i == 87 || i == 88) {
        assert(b->touched && !b->auth);
    } else if (i == 51 || i == 72 || i == 73) {
    } else if (i == 70 || i == 60 || i == 66 || i == Shell) {
        assert(i != 66 || b->op == 65);
        assert(b->touched);
        if (string(pass) != "demo")
            return 1;
        b->op = i;
    } else
        assert(false);
    return 0;
}
extern "C" int local_media(Backend *b,int op,const char *path,size_t index,char *out,size_t cap) {
    assert(b && b->auth && b->touched && index==0 && string_view(path)=="home/test.img");
    b->op=op+200;
    if(op==1||op==2)snprintf(out,cap,"fixture #2, 16 MiB");
    else if(op==4)snprintf(out,cap,"done sha256");
    else assert(op==3);
    return 0;
}
extern "C" const char *product_name() { return "POCO Pad X1"; }
extern "C" const char *admin(Backend *, size_t i) { return i ? nullptr : "demo"; }
extern "C" const char *system_locale() { return "tr_TR.UTF-8"; }
int main() {
    assert(EBADMSG == 74);
    Panel p;
    assert(p.init("/usr/share/fonts/google-noto/NotoSans-Regular.ttf", true));
    Backend b;
    UI ui(p, &b);
    assert(ui.login && ui.screenSeconds==60);
    {
        int wifi[2],ram[2];
        assert(!socketpair(AF_UNIX,SOCK_STREAM,0,wifi));
        assert(!socketpair(AF_UNIX,SOCK_STREAM,0,ram));
        Backend owner;
        owner.fd=wifi[0];owner.ramFd=ram[0];owner.parallel=true;
        UI live(p,&owner);
        live.netFd=wifi[0];live.serialLive=true;live.serviceFiles=true;
        live.remoteInfo={"1"};live.go(Home);
        live.touchPress=true;live.press(Shell);
        assert(live.page==Chroot);
        live.press(RamStart);
        assert(live.page==Terminal && live.ramLive && owner.op==Shell);
        assert(live.terminalFd==ram[0] && live.netFd==wifi[0]);
        live.netBusy=2;
        assert(write(wifi[1],"\0\0\0",3)==3 && write(ram[1],"ready",5)==5);
        live.terminalRead(wifi[0]);
        live.netRead();
        assert(live.netBusy==0 && live.ramLive && live.lines.back().empty());
        live.terminalRead(ram[0]);
        assert(live.lines.back()=="ready");
        live.terminalRead(ram[0]);
        assert(live.page==Terminal);
        live.type("help");
        char bytes[4];assert(read(ram[1],bytes,4)==4 && string_view(bytes,4)=="help");
        assert(live.dispatchService({"status","--json"}).find("\"terminal\":true")!=string::npos);
        live.press(Back);
        assert(!live.ramLive && live.terminalFd<0 && owner.closed==1 && live.serviceFiles &&
               live.serialLive && live.netFd==wifi[0] && live.remoteInfo.size()==1);
        live.serviceFiles=false;
        live.press(Shell);live.press(ChrootStart);
        assert(live.page==Notice && live.netFd==wifi[0] && !live.ramLive);
        live.go(Chroot);live.press(RamStart);
        close(ram[1]);live.terminalRead(ram[0]);
        assert(owner.closed==2 && live.page==Home && live.netFd==wifi[0] && live.serialLive);
        live.netFd=-1;live.serialLive=false;live.adbLive=true;owner.online=true;
        live.press(Shell);live.press(RamStart);
        assert(live.adbLive && live.page==Terminal && live.ramLive);
        live.screenLock();
        assert(!live.adbLive && !live.ramLive && owner.closed==3);
        close(wifi[0]);close(wifi[1]);close(ram[0]);
    }
    {
        Backend local;
        int sockets[2];
        assert(!socketpair(AF_UNIX,SOCK_STREAM,0,sockets));local.fd=sockets[0];
        local.touched=true;
        UI listener(p,&local);
        listener.go(Auth);listener.request=FileAuth;listener.destination=Home;
        listener.adbAfterLogin=true;
        listener.press(UnlockSideload);
        assert(local.op==-1 && listener.page==Auth);
        listener.touchPress=true;
        listener.append("demo");listener.press(Unlock);
        assert(listener.adbStarting && listener.netFd==sockets[0] && listener.offlineFiles);
        assert(write(sockets[1],"\0",1)==1);listener.netRead();
        assert(listener.adbLive && listener.page==Sharing && local.op==80);
        listener.press(Back);assert(listener.page==Home && listener.adbLive);
        listener.press(ShowAdb);listener.press(Stop);
        assert(!listener.adbLive && listener.page==Home && listener.netFd==sockets[0]);
        listener.serialLive=true;listener.offlineFiles=false;listener.go(Usb);
        listener.usbTab=0;listener.press(620);listener.press(636);
        assert(listener.adbLive && !listener.serialLive && listener.netFd==sockets[0] && local.op==80);
        listener.press(Back);listener.go(Usb);listener.usbTab=4;listener.press(737);
        assert(!listener.adbLive && listener.request==96 && listener.page==Sharing && local.op==96);
        listener.press(Stop);
        assert(listener.page==Usb && listener.netFd==sockets[0] && local.op==111);
        listener.serialLive=true;listener.press(737);
        assert(!listener.serialLive && listener.netFd==sockets[0] && local.op==96);
        listener.checkSharing();
        assert(listener.page==Usb && listener.netFd==sockets[0] && local.op==111);
        for(int mode:{12,59,81,83,84}){
            listener.begin(mode,Sharing);
            assert(listener.sharedUsb && local.op==mode && listener.netFd==sockets[0]);
            listener.press(Stop);
            assert(!listener.sharedUsb && listener.page==Usb && local.op==111 && listener.netFd==sockets[0]);
        }
        listener.usbTab=4;
        listener.zipVerified=true;listener.press(739);
        assert(listener.page==Auth && listener.request==100);
        listener.append("WRONG");listener.press(Unlock);
        assert(listener.netFd==sockets[0] && listener.page==Auth && local.op==111);
        listener.press(Back);
        close(sockets[0]);close(sockets[1]);local.parallel=false;local.fd=-1;
        listener.screenLock();listener.wake(true);
        listener.append("demo");listener.press(UnlockSideload);
        assert(listener.page==Auth && !listener.adbLive);
        listener.touchPress=true;listener.press(UnlockSideload);
        assert(listener.page==Sharing && listener.request==96 && !listener.adbLive && local.op==96);
        listener.press(Stop);
        assert(listener.page==Usb && listener.usbTab==4 && !listener.zipVerified);
        listener.zipVerified=listener.olderZip=listener.dualZip=true;
        listener.press(739);
        assert(listener.page==Usb && !listener.reviewedOlder);
        listener.press(741);
        assert(listener.reviewedOlder && listener.page==Usb);
    }
    {
        using namespace grafit::fastboot;
        assert(!canInstall(stable,1,true) && !canInstall(plasma,1,false));
        assert(!canInstall(plasma,2,true) && canInstall(plasma,1,true));
        assert(plasma.count==6 && string(plasma.members[5].name)=="boot_b");
        assert(!ui.adbAfterLogin);
        Panel surface;
        surface.w=85;surface.h=53;surface.stride=96;
        vector<Color> fb(surface.h*surface.stride);
        surface.scan=fb.data();
        surface.pixels.resize(surface.w*surface.h);
        for(unsigned i=0;i<surface.pixels.size();i++)surface.pixels[i]=i+1;
        for(int angle=0;angle<4;angle++){
            surface.rotate(angle);
            fill(fb.begin(),fb.end(),0);
            surface.blit(surface.pixels.data()+3*surface.logicalW,7,surface.logicalH-5);
            for(int y=0;y<surface.h;y++)for(int x=0;x<int(surface.stride);x++){
                auto [u,v]=surface.logical(x,y);
                bool changed=x<surface.w && v>=7 && v<surface.logicalH-5;
                assert(fb[y*surface.stride+x]==(changed?surface.pixels[(v-4)*surface.logicalW+u]:0));
            }
        }
        surface.scan=nullptr;
    }
    {
        UI sample(p,nullptr);
        p.rotate(0);
        sample.go(Home);sample.draw();
        Device touch;touch.mt=true;touch.down=true;
        touch.ax.maximum=p.w-1;touch.ay.maximum=p.h-1;touch.x=p.w/2;touch.y=1;
        assert(touch.report(sample,p));
        for(int i=2;i<sample.H/2;i++){
            touch.y=i;
            assert(touch.report(sample,p));
        }
        assert(sample.shadePull==0);
        int last=touch.y;
        touch.y=2;
        touch.motion(sample);
        assert(sample.shadePull==last-1);
        touch.y=last;touch.down=false;
        assert(touch.report(sample,p) && sample.quickOpen);
        sample.press(Back);
        vector<Color> fb(p.pixels.size());
        p.scan=fb.data();auto stride=p.stride;p.stride=p.w;
        sample.screenLock();sample.draw();
        touch.y=sample.H-1;touch.down=true;
        touch.report(sample,p);
        touch.y=100;touch.report(sample,p);touch.motion(sample);sample.draw();
        assert(sample.layer==UI::Layer::Lock && sample.lockLift==sample.H-101);
        sample.cancelSlide();sample.draw();
        assert(sample.plane.empty());
        sample.go(Home);sample.draw();
        sample.tap(30,2,true,true);sample.slideShade(200);sample.draw();
        assert(sample.layer==UI::Layer::Shade);
        sample.slideShade(50);sample.draw();
        assert(equal(fb.begin()+48*p.w,fb.end(),p.pixels.begin()+48*p.w));
        sample.tap(30,2,false,true);sample.draw();
        assert(sample.plane.empty());
        sample.statusOpen=sample.quickOpen=true;sample.draw();
        sample.tap(30,sample.H-2,true,true);
        sample.slideShade(sample.H/2);sample.draw();
        assert(sample.layer==UI::Layer::Shade && sample.shadeClosing);
        assert(equal(fb.begin()+(sample.H/2+3)*p.w,fb.end(),p.pixels.begin()+(sample.H/2+3)*p.w));
        sample.tap(30,sample.H/2,false,true);sample.draw();
        assert(!sample.quickOpen && !sample.statusOpen && sample.plane.empty());
        p.scan=nullptr;p.stride=stride;
    }
    {
        Backend boot;
        UI q(p,&boot);
        q.tr=q.turkish=true;
        q.go(Home);
        q.draw();
        q.tap(q.W/2,2,true,true);
        q.slideShade(q.H/2);
        q.draw();
        q.tap(q.W/2,q.H/2,false,true);
        assert(q.statusOpen && q.quickOpen);
        q.draw();
        auto button=[&](int id){
            auto it=find_if(q.buttons.begin(),q.buttons.end(),[&](auto btn){return btn.id==id;});
            assert(it!=q.buttons.end());return *it;
        };
        auto rotate=button(UI::QuickRotate);
        bool before=q.locked;
        int rx=rotate.x+rotate.w/2,ry=rotate.y+rotate.h/2;
        q.tap(rx,ry,true,true);q.slideShade(ry-q.u(16));q.draw();
        q.tap(rx,ry,false,true);q.draw();
        assert(q.quickOpen && before==q.locked);
        q.tap(rx,ry,true,true);q.tap(rx,ry,false,true);q.draw();
        assert(q.quickOpen && before!=q.locked);
        auto level=button(UI::QuickLevel);
        int old=q.manualBrightness;
        q.tap(level.x,level.y,true,true);q.slideShade(0,level.x+1);
        q.tap(level.x+1,0,false,true);
        assert(!q.statusOpen && !q.quickOpen && q.manualBrightness==old);
        q.statusOpen=q.quickOpen=true;q.draw();
        q.b=nullptr; // Synthetic panel, never write the host backlight.
        q.tap(level.x+level.w/2,level.y,true,true);
        q.slideShade(level.y+1,level.x+level.w*3/4);
        assert(q.shadeStart<0 && q.quickOpen && q.dragControl==UI::QuickLevel);
        q.tap(level.x+level.w*3/4,level.y,false,true);
        assert(q.quickOpen && q.dragControl<0);
        assert(q.manualBrightness>=74 && q.manualBrightness<=75);q.b=&boot;
        q.statusOpen=q.quickOpen=true;q.draw();
        q.tap(q.W/2,q.H-2,true,true);q.slideShade(q.H/2);q.tap(q.W/2,q.H/2,false,true);
        assert(!q.quickOpen && !q.statusOpen && q.page==Home);
        q.statusOpen=q.quickOpen=true;q.draw();
        q.press(Back);
        assert(!q.statusOpen);
        for(int key:{KEY_POWER,KEY_VOLUMEDOWN}){
            q.key(key,1);
            q.key(key==KEY_POWER?KEY_VOLUMEDOWN:KEY_POWER,1);
            assert(q.shotChord && q.page==Home && !q.toastText.empty());
            q.key(KEY_POWER,0);q.key(KEY_VOLUMEDOWN,0);
            assert(!q.shotChord && q.powerDue==Clock::time_point{});
        }
        q.key(KEY_POWER,1);q.key(KEY_POWER,0);
        assert(q.page==LockedScreen && !q.canCapture());
        boot.remember=true;
        q.wake(true);
        assert(q.page==Home && boot.auth && q.sessionLive);
        q.animationFrame=q.unlockStart=Clock::now();
        q.motionTick(q.unlockStart+milliseconds(90));
        q.draw();
        assert(q.unlockProgress>0 && q.unlockProgress<1);
        q.motionTick(q.unlockStart+milliseconds(350));
        assert(q.unlockProgress==1);
        q.screenLock();
        boot.remember=false;
        q.wake(true);
        assert(!boot.auth && q.page==Auth && !q.canCapture());
        Panel native;
        native.mode.hdisplay=3200;native.mode.vdisplay=2136;
        auto m=native.mode;
        m.vrefresh=144;m.flags=DRM_MODE_FLAG_INTERLACE;
        native.rememberMode(m);
        assert(!native.panelModes[3].vrefresh);
        m.flags=0;m.hdisplay=1920;native.rememberMode(m);
        assert(!native.panelModes[3].vrefresh);
        m.hdisplay=native.mode.hdisplay;
        for(int hz:Panel::rates){m.vrefresh=hz;native.rememberMode(m);}
        assert(native.panelModes[3].vrefresh==144 && !native.setRate(144) && !native.setRate(75));
    }
    ui.login=false; // Also exercise the explicitly opted-out and guest flows.
    ui.tr = true;
    {
        UI drag(p,nullptr);
        drag.W=1200;drag.H=800;
        drag.go(Settings);drag.buttons={{100,100,400,50,Brightness,{}}};
        drag.tap(180,120,true,true);
        assert(drag.manualBrightness==20);
        drag.moveControl(400,false);
        assert(drag.manualBrightness==75);
        drag.tap(900,120,false,true);
        assert(drag.dragControl==-1 && drag.manualBrightness==100);
        drag.key(KEY_POWER,1);drag.key(KEY_POWER,0);
        assert(drag.page==LockedScreen&&!drag.backlightOff);
        UI demo(p, nullptr);
        assert(i18n::installed("tr_TR.UTF-8")->code == "tr");
        assert(i18n::installed("sr_RS.UTF-8@latin")->code == "sr@latin");
        assert(i18n::installed("pt_BR.UTF-8")->code == "pt_BR");
        assert(i18n::installed("zh_HK")->code == "zh_TW");
        assert(!i18n::installed("xx_XX"));
        assert(demo.setLocale("tr") && demo.t("Lock rotation") == "Yönü kilitle");
        assert(demo.setLocale("de") && demo.L("Ayarlar", "Settings") == "Einstellungen");
        assert(!demo.setLocale("../tr") && demo.localeCode() == "de");
        assert(demo.setLocale("en") && demo.L("Ayarlar", "Settings") == "Settings");
        demo.press(Language);
        assert(demo.languageOpen);
        for (int i=0; i<UI::languagePages; ++i) {
            demo.draw();
            demo.press(LangFirst+UI::perPage+1);
        }
        demo.press(Back);
        assert(!demo.languageOpen && demo.page==Home);
        demo.go(Settings);
        demo.settingsTab = 3;
        demo.languagePage = 0;
        for (size_t i=0;i<size(i18n::locales);++i) {
            if (i%UI::perPage == 0) {
                if (i) demo.press(LangFirst+UI::perPage+1);
                demo.draw();
            }
            demo.press(LangFirst+i%UI::perPage);
            const auto &l = i18n::locales[i];
            assert(demo.localeCode() == l.code);
            assert(l.lookup("Language name") != "Language name");
            assert(demo.t("untranslated") == "untranslated");
            assert(l.lookup("Settings") != "Settings" || l.code.starts_with("en"));
            assert(!demo.turkish);
        }
        assert(demo.setLocale("ja") && demo.L("Dosyalar", "Files") == "ファイル");
        for (auto &l : i18n::locales) {
            assert(demo.setLocale(l.code));
            assert(demo.t("Thursday")==l.lookup("Thursday"));
            auto language=demo.healthLanguage();
            assert(language("Şarj oluyor", "Charging")==l.lookup("Charging"));
            assert(language("Önceki açılış", "Previous boot")==l.lookup("Previous boot"));
            for (auto &entry : UI::qrData)
                for (int col : {1,2}) assert(demo.t(entry[col]).data()!=entry[col]);
        }
        for (int rotation : {0,1}) {
            p.rotate(rotation);
            UI files(p,nullptr);
            files.scale=12;
            files.go(Manager);
            for (auto code : {"ar","fa","he","ug","en"}) {
                assert(files.setLocale(code));
                files.draw();
                auto findButton = [&](int id) {
                    auto it = find_if(files.buttons.begin(),files.buttons.end(),
                                      [id](auto &btn) { return btn.id==id; });
                    assert(it!=files.buttons.end());
                    return *it;
                };
                auto back = findButton(Back);
                auto more=findButton(UI::FileOptions);
                assert(back.y+back.h<=more.y && findButton(UI::FindFile).y==more.y);
                assert(findButton(ToHome).y>=files.bottom);
                files.press(UI::FileOptions);
                files.draw();
                for(auto id:{UI::ViewList,UI::ViewGrid,UI::ViewColumns,UI::DualPane,UI::OrderFiles,UI::ToggleDot,UI::ReloadFiles})
                    assert(findButton(id).y+findButton(id).h<=files.H);
                files.press(UI::CloseMenu);
            }
        }
        p.rotate(0);
        for (auto &m : i18n::masks) {
            assert(i18n::mask(m.text) == &m);
            assert(p.shapedLabel(m.text, 20, 50, 32, 0xffffff, 400, 0));
        }
        printf("PASS %zu Recovery locales and %zu shaped labels\n", size(i18n::locales), size(i18n::masks));
    }
    {
        UI demo(p, nullptr);
        using G = UI::G;
        demo.draw();
        // Filled signal fans and corner badges must also fit on the narrow bar.
        UI::Indicator link{G::Wifi, "Wi-Fi", "", demo.fg, 82, "6"};
        assert(demo.cornerText(link) && demo.itemWidth(link, 30) == 36);
        link.badge = G::Alert;
        assert(demo.itemWidth(link, 30) == 54);
        link.tag = "ADB";
        assert(!demo.cornerText(link));
        auto coverage = [&](G glyph, int level = -1) {
            p.box(0, 0, 48, 48, demo.bg);
            grafit::symbol(p, {0, 0, 48, 48}, glyph, demo.fg, demo.bg, level);
            int pixels = 0;
            for (int y = 0; y < 48; ++y)
                for (int x = 0; x < 48; ++x)
                    pixels += p.pixels[y * p.logicalW + x] == demo.fg;
            return pixels;
        };
        assert(coverage(G::Signal1) < coverage(G::Signal2));
        assert(coverage(G::Signal2) < coverage(G::Wifi));
        assert(coverage(G::Battery, 0) < coverage(G::Battery, 50));
        assert(coverage(G::Battery, 50) < coverage(G::Battery, 100));
        demo.health.present = 0;
        assert(demo.powerIndicator().badge == G::Cross);
        demo.health.present = 1;
        demo.health.powerHealth = "Overheat";
        assert(demo.powerIndicator().badge == G::Hot);
        demo.health.powerHealth = "Good";
        demo.health.powerState = "Charging";
        demo.health.powerPhase = "Fast";
        demo.signals.usbOnline=1;
        demo.usbStatus={"device","configured","high-speed","super-speed","PD","5.0 V · 0.42 A · 2.1 W","—"};
        assert(demo.powerIndicator().badge == G::Bolt);
        assert(demo.powerIndicator().description.find("2.1 W")!=string::npos);
        demo.signals.bluetooth = demo.signals.pairedLink = true;
        for (int n = 0; n <= 100; ++n) {
            demo.signals.accessory = n;
            auto items = demo.statusItems();
            auto it = find_if(items.begin(), items.end(),
                              [](const auto &i) { return i.icon == G::BtLive; });
            assert(it != items.end() && it->level == ((n + 5) / 10) * 10);
            assert(demo.accessoryCell(*it));
        }
        demo.go(Transfer);
        demo.operation = 7;
        assert(demo.workIndicator().icon == G::Backup);
        demo.press(UI::StatusToggle);
        demo.draw();
        demo.key(KEY_ESC, 1);
        assert(!demo.statusOpen && demo.page == Transfer && !demo.cancelling);
        demo.go(Auth);
        demo.append("x");
        demo.press(UI::StatusToggle);
        demo.draw();
        demo.key(KEY_W, 1);
        assert(demo.statusOpen && demo.len == 1);
        demo.screenLock();
        assert(!demo.statusOpen && demo.page == LockedScreen && !demo.len);
    }
    auto click = [&](int id, bool touch = true) {
        ui.draw();
        for (auto hit : ui.buttons)
            if (hit.id == id) {
                int x = hit.x + hit.w / 2, y = hit.y + hit.h / 2;
                ui.tap(x, y, true, touch);
                ui.tap(x, y, false, touch);
                return;
            }
        fprintf(stderr, "No target %d in %d\n", id, ui.page);
        abort();
    };
    {
        ui.request=UI::FirstUser;ui.go(Auth);
        ui.append("ada");click(Unlock);assert(ui.request==UI::FirstPass);
        ui.append("test-1234567");click(Unlock);assert(ui.request==UI::FirstRepeat);
        ui.append("wrong");click(Unlock);assert(ui.request==UI::FirstPass && ui.firstSecret[0]==0);
        ui.append("test-1234567");click(Unlock);ui.append("test-1234567");
        click(Unlock,false);assert(b.op!=107);click(Unlock);
        assert(b.op==107 && ui.firstName.empty() && !ui.len && ui.firstSecret[0]==0);
        ui.request=UI::FirstPass;ui.go(Auth);ui.append("test-1234567");click(Unlock);
        ui.screenLock();assert(!ui.firstSecret[0] && !ui.len);
        b=Backend{};ui.go(Home);
    }
    {
        int pair[2];
        assert(socketpair(AF_UNIX,SOCK_STREAM,0,pair)==0);
        b.fd=pair[0];
        b.guest=true;
        click(ToolFirst+1);
        click(735);
        assert(ui.usbTab==4 && ui.page==Usb);
        ui.draw();
        click(737,false);
        assert(ui.page==Usb);
        click(Back);
        click(ToolFirst+1);
        click(OpenSsh);
        assert(ui.page==Network && ui.netBusy==-1);
        assert(write(pair[1],"\0",1)==1);
        ui.netRead();
        click(733);
        assert(ui.page==Auth && ui.request==98);
        ui.append("short");
        click(Unlock);
        assert(ui.error==1 && ui.netBusy==0);
        ui.wipe();
        ui.append("test-only-demo");
        click(Unlock);
        assert(ui.page==Network && ui.len==0 && ui.netBusy==19);
        char frame[24];
        assert(read(pair[1],frame,sizeof(frame))==17 && frame[0]==19);
        assert(write(pair[1],"\1\7\0offline",10)==10);
        ui.netRead();
        ui.endSession();
        close(pair[0]);close(pair[1]);
        b.fd=-1;b.guest=false;
        ui.go(Home);
    }
    auto signin = [&] {
        assert(ui.page == Auth);
        ui.append("demo");
        click(Unlock);
        assert(b.auth && !ui.len && !ui.pass[0]);
    };
    click(ToolFirst + 5);
    click(ChrootPage);
    assert(ui.page == Chroot);
    click(Back);
    assert(ui.page == SectionMenu && ui.section == 5);
    click(ToHome);
    click(ToolFirst + 1);
    click(DeviceInfo);
    assert(ui.statusOpen);
    click(Back);
    assert(!ui.statusOpen && ui.page == Usb);
    click(ToHome);
    click(ToolFirst, false);
    assert(ui.page == Notice && !b.auth);
    click(Back);
    click(ToolFirst);
    ui.append("wrong");
    click(Unlock);
    assert(ui.page == Auth && !ui.len && !ui.pass[0] && !b.auth);
    signin();
    assert(ui.page == Manager && ui.items.size() == 2);
    {
        auto save=ui.items;
        for(int k=0;k<28;k++)ui.items.push_back(save.back());
        ui.draw();
        const auto key=*find_if(ui.buttons.begin(),ui.buttons.end(),[](auto &v){return v.id==EntryFirst;});
        int x=key.x+key.w/2,y=key.y+key.h/2;
        ui.tap(x,y,true,true);
        ui.fileMotion(x,y-ui.rowPixels*2-10);
        assert(ui.scrolling&&ui.fileOffset==2&&ui.scrollShift==-10);
        ui.draw();ui.tap(x,y-ui.rowPixels*2-10,false,true);
        ui.scrollTick(Clock::now()+milliseconds(160));
        assert(!ui.scrolling&&!ui.scrollShift&&ui.overlay==UI::Overlay::None);
        ui.items=save;ui.fileOffset=0;
    }
    click(UI::FirstMenu+1);click(UI::Properties);
    assert(ui.overlay==UI::Overlay::Report&&ui.previewData.find("UID  1000")!=string::npos);
    click(UI::Checksum);assert(b.op==27&&b.a=="home/Not.txt");
    ui.progress();click(UI::CloseMenu);
    for(int mode:{UI::DiskUsage,UI::Duplicates}){
        click(UI::Analyze);click(mode);
        assert(ui.page==Transfer&&b.op==(mode==UI::DiskUsage?25:26)&&b.a=="home");
        ui.progress();assert(ui.overlay==UI::Overlay::Report);
        click(UI::CloseMenu);
    }
    click(UI::AddressBar);
    ui.wipe();ui.append("/etc");click(Unlock);
    assert(ui.page==EditName&&ui.error);
    ui.wipe();ui.append("home/Docs/");click(Unlock);
    assert(ui.page==Manager&&ui.folder=="home/Docs");
    click(FileParent);
    click(UI::FileOptions);click(UI::DualPane);click(UI::OtherPane);click(FileUsb);click(UI::OtherPane);
    assert(ui.viewMode==3&&ui.otherPath=="usb"&&ui.folder=="home");
    click(UI::SelectFiles);click(EntryFirst);click(EntryFirst+1);
    assert(ui.marked.size()==2);
    ui.draw();
    for(auto btn:ui.buttons)if(btn.id==EntryFirst+1){
        auto zone=ui.dropZone;
        int x=zone.x+zone.w/2,y=zone.y+zone.h/2;
        ui.tap(btn.x+btn.w/2,btn.y+btn.h/2,true,true);
        ui.fileMotion(x,y);
        assert(ui.dragging);
        ui.tap(x,y,false,true);break;
    }
    assert(ui.page==FileConfirm&&ui.taskCount==2&&ui.jobPath=="usb");
    click(FileApply);assert(ui.page==Transfer&&ui.fileQueue&&b.op==30&&b.a=="home/Docs\nhome/Not.txt");
    click(UI::QueuePause);assert(b.op==23&&ui.paused);
    click(UI::QueueBackground);assert(ui.page==Manager&&ui.jobRunning());
    click(EntryFirst+1);assert(b.op==16&&ui.operation==30);click(UI::CloseMenu);
    click(UI::QueuePause);assert(b.op==24&&!ui.paused);
    click(UI::QueueOpen);assert(ui.page==Transfer);
    ui.progress();assert(!ui.fileQueue&&ui.page==Notice);click(Back);
    click(FileHome);click(UI::FileOptions);click(UI::ViewList);
    click(EntryFirst + 1);
    assert(ui.page==Manager&&ui.overlay==UI::Overlay::Preview&&ui.previewData.starts_with("first"));
    click(UI::CloseMenu);
    assert(ui.overlay==UI::Overlay::None);
    click(UI::FirstMenu+1);
    click(UI::SwitchMenu);
    click(UI::EncryptFile);
    ui.append("short");click(Unlock);
    assert(ui.page==EditName&&ui.error&&!ui.len);
    ui.append("test only phrase");click(Unlock);
    assert(ui.page==Transfer&&b.op==17&&b.c=="home/Not.txt.ukeenc\ntest only phrase"&&!ui.len);
    ui.progress();
    assert(ui.page==Manager);
    ui.items[1].name="test.img";
    click(UI::FirstMenu+1);click(UI::SwitchMenu);
    click(UI::WriteImage,false);
    assert(ui.overlay==UI::Overlay::More);
    click(UI::WriteImage);click(UI::FirstTarget);
    assert(ui.overlay==UI::Overlay::Image);
    click(UI::ConfirmImage);
    assert(ui.page==EditName&&ui.reviewRange.find("fixture")!=string::npos);
    ui.append("WRITE");click(Unlock);
    assert(ui.page==EditName&&!ui.len&&b.op==202);
    ui.writeAfter=Clock::time_point{};
    ui.append("WRITE");click(Unlock,false);
    assert(ui.page==EditName&&!ui.len&&b.op==202);
    ui.append("WRITE");click(Unlock);
    assert(ui.page==Transfer&&b.op==203);
    ui.progress();
    assert(ui.page==Notice);click(Back);
    assert(ui.page==Manager);
    click(UI::FileOptions);click(UI::ReloadFiles);
    click(UI::FileOptions);click(UI::ViewGrid);
    assert(ui.viewMode==1);
    ui.draw();
    for(auto hit:ui.buttons)if(hit.id==EntryFirst+1){
        int x=hit.x+hit.w/2,y=hit.y+hit.h/2;
        ui.tap(x,y,true,true);
        ui.fileHeld(Clock::now()+milliseconds(510));
        ui.tap(x,y,false,true);break;
    }
    assert(ui.page==Manager&&ui.overlay==UI::Overlay::Context);
    ui.draw();
    assert(ui.floating.w<ui.W && ui.floating.h<ui.H);
    ui.tap(0,0,true,true);ui.tap(0,0,false,true);
    assert(ui.overlay==UI::Overlay::None);
    click(UI::FileOptions);click(UI::ViewColumns);
    click(EntryFirst+1);
    assert(ui.overlay==UI::Overlay::None&&!ui.previewData.empty());
    click(UI::MoreActions);
    click(DetailFirst);
    assert(ui.clip == "home/Not.txt");
    click(EntryFirst);
    assert(ui.page==Manager&&ui.folder=="home/Docs");
    click(FilePaste);
    click(FileApply);
    assert(ui.page == Transfer && b.op == 1 && b.a == "home/Not.txt" && b.c == "home/Docs/Not.txt");
    ui.progress();
    assert(ui.page == Notice);
    click(Back);
    assert(!b.auth && ui.items.empty());
    ui.login = true;
    ui.screenLock();
    ui.draw();
    ui.tap(100,700,true,true);
    ui.slideTo(655);
    ui.slideFrame(Clock::now());
    assert(ui.dirty && ui.lockLift==45 && ui.page==LockedScreen && !b.auth);
    ui.draw();
    ui.tap(100,655,false,true);
    ui.slideFrame(Clock::now()+milliseconds(180));
    assert(ui.lockLift==0 && ui.page==LockedScreen && !b.auth);
    ui.tap(100,700,true,true);
    ui.slideTo(200);
    assert(ui.lockLift>ui.H/9 && ui.page==LockedScreen);
    ui.tap(100,200,false,true);
    assert(ui.openingLock&&ui.page==LockedScreen);
    ui.slideFrame(Clock::now()+milliseconds(75));
    assert(ui.page==LockedScreen&&ui.lockLift>500);
    ui.slideFrame(Clock::now()+milliseconds(310));
    assert(!ui.lockLift && ui.lockFrame==Clock::time_point{});
    {
        Backend test;
        UI pending(p,&test);
        test.waiting = test.touched = test.auth = true;
        pending.serialLive=pending.sessionLive=true;
        pending.request=82;
        pending.go(Sharing);
        pending.draw();
        pending.checkSerial();
        assert(pending.page==Notice && !pending.serialLive && pending.sessionLive && test.auth);
        pending.login=true;
        pending.sessionLive=test.auth=false;
        pending.request=80;
        pending.go(Sharing);
        pending.draw();
        pending.checkSharing();
        assert(pending.page==Notice && pending.sessionLive && test.auth);
    }
    signin();
    assert(ui.page == Home && b.actions == 3);
    click(ToolFirst);
    click(UI::FileOptions);click(UI::ViewList);
    click(UI::FirstMenu+1);
    click(UI::SwitchMenu);
    click(DetailFirst + 3);
    assert(ui.octal() == "640");
    click(ModeFirst + 2);
    click(FileApply);
    assert(ui.page == Manager);
    click(ToHome);
    assert(b.auth && ui.items.empty());
    click(ToolFirst + 2);
    assert(ui.page == SectionMenu);
    click(CopyToUsb);
    click(EntryFirst);
    click(FileTarget);
    click(FileApply);
    assert(ui.page == Transfer && b.op == 7 && b.a == "home/Docs" && b.c.starts_with("usb/Uke-"));
    ui.progress();
    click(Back);
    assert(ui.page == SectionMenu);
    click(ToHome);
    click(ToolFirst + 6);
    click(OpenPlanner);
    assert(ui.page == Planner);
    assert(ui.plan.screen == UI::PMap);
    click(UI::PPhysical);
    click(Back);
    assert(ui.plan.screen == UI::PMap);
    click(ToHome);
    assert(ui.page == Home && b.actions == 3);
    assert(ui.hardwareKeyboard == false);
    click(ScreenLock);
    assert(!b.auth && ui.page == LockedScreen && ui.terminalFd == -1 && ui.items.empty() &&
           ui.clip.empty());
    ui.login = false;
    ui.wake(true);
    ui.slot = 2;
    click(ToolFirst + 7);
    click(SettingsFirst + 5);
    signin();
    assert(!ui.slotReady);
    click(ToHome);
    click(ChrootPage);
    assert(ui.page == Chroot);
    click(ChrootStart, false);
    assert(ui.page == Chroot);
    click(ChrootStart);
    assert(ui.page == Auth);
    ui.append("demo");
    click(Unlock);
    assert(ui.page == Terminal && b.op == 60 && !ui.len);
    click(Back);
    {
        click(ChrootPage);
        click(RepairReview);
        assert(ui.page != Auth && ui.page != Terminal && b.op != 65);
        click(RepairStart, false);
        assert(ui.page != Auth && b.op != 65);
        click(Back);
        assert(ui.page == Chroot);
        click(RepairReview);
        click(RepairStart);
        assert(ui.page == Auth && b.op == 65);
        ui.append("wrong");
        click(Unlock);
        assert(ui.page == Auth && !ui.len && b.op == 65);
        ui.append("demo");
        click(Unlock);
        assert(ui.page == Terminal && b.op == 66 && !ui.len);
        click(Back);
        assert(ui.page == Home && !b.auth);
    }
    // An unconfirmed plan cannot write. Footer reads and display changes
    {
        int fds[2];
        assert(socketpair(AF_UNIX,SOCK_STREAM,0,fds)==0);
        b.fd=fds[0];
        click(ChrootPage);
        click(RamStart,false);
        assert(ui.page==Chroot);
        click(RamStart);
        assert(ui.page==Auth);
        ui.append("demo");
        click(Unlock);
        assert(ui.page==Terminal&&b.op==Shell&&ui.terminalFd==fds[0]);
        ui.output("\033[3");
        ui.output("2mçalış\033[0m\n\033[38;2;11;22;33mörnek\033[0m");
        assert(ui.lines[0]=="çalış"&&ui.termInks[0].front()==0x8edb9f);
        assert(ui.termInks[1][0]==0x0b1621);
        ui.draw();
        int x=ui.termArea.x,y=ui.termArea.y;
        ui.tap(x,y,true,true);ui.tap(x+3*ui.termWidth,y,false,true);
        click(UI::TermCopy);
        assert(ui.termClip=="çal");
        click(UI::TermPaste);
        char bytes[16];
        int n=read(fds[1],bytes,sizeof(bytes));
        assert(n==4&&string_view(bytes,n)=="çal");
        ui.output("\n\033]52;c;discard\007");
        assert(ui.lines.back().empty());
        ui.output("\033[2J\033[H");
        assert(ui.lines.size()==1&&ui.termClip.empty());
        for(int i=0;i<400;++i)ui.output("on\n");
        assert(ui.lines.size()<=256&&ui.termInks.size()==ui.lines.size());
        click(UI::TermOlder);
        assert(ui.termScroll>0);
        click(UI::TermNewer);
        click(Back);
        assert(ui.termClip.empty()&&ui.lines.size()==1&&ui.terminalFd<0);
        close(fds[0]);close(fds[1]);
        b.fd=-1;
    }
    // do not count as touch confirmation.
    click(ToolFirst + 6);
    click(OpenPlanner);
    signin();
    ui.installation = {};
    auto &disk = ui.installation;
    disk.lun = "sda";
    disk.root = "userdata";
    disk.fedora = true;
    disk.valid = true;
    disk.kind = grafit::InstallKind::LinuxOnly;
    for (int n = 0; n < 11; n++)
        disk.partitions.push_back({"sda", "sda" + to_string(n + 1),
                                   n == 10 ? "userdata" : "reserved" + to_string(n),
                                   grafit::MiB * n, grafit::MiB, "8:" + to_string(n + 1), 0});
    ui.fillPhysical();
    click(UI::PPhysical);
    click(UI::PNext);
    assert(ui.plan.offset == 7);
    click(UI::PPick + 3);
    assert(ui.plan.selected == 10);
    click(Back);
    click(UI::PPrev);
    assert(!ui.plan.offset);
    click(UI::PPick);
    ui.draw();
    for (auto &v : ui.buttons)
        assert(v.id != UI::PMixed && v.id != UI::PSingle);
    click(Back);
    click(UI::PFilter);
    assert(ui.plan.rows.size() == 1);
    click(UI::PPick);
    click(UI::PMixed);
    ui.plan.dual.pool = 463 * grafit::GiB;
    click(UI::PReview);
    click(UI::PGates);
    assert(ui.plan.local);
    click(UI::PAttest, false);
    assert(!ui.plan.backup);
    ui.press(UI::PCommit);
    assert(!ui.plan.checked);
    click(UI::PAttest);
    assert(ui.plan.backup);
    click(Back);
    assert(!ui.plan.backup);
    ui.login = true;
    int startup[2];
    assert(!socketpair(AF_UNIX,SOCK_STREAM,0,startup));b.fd=startup[0];
    for (int k = 0; k < 4; k++) {
        ui.go(Usb);
        ui.usbTab = 0;
        b.auth = true;
        ui.sessionLive = true;
        click(620 + k, false);
        assert(ui.page == Usb);
        click(620 + k);
        if (k == 0 || k == 2) {
            assert(ui.page == Usb && ui.usbTab == 3);
            click(636, false);
            assert(ui.page == Usb);
            click(636);
            assert(ui.page == Sharing && ui.request == 80+k);
            if(k==2)assert(b.auth && ui.sessionLive && ui.serialLive);
        }
        if(k==0){
            assert(ui.adbStarting && ui.offlineFiles);
            assert(write(startup[1],"\0",1)==1);ui.netRead();
        }
        assert(ui.page == Sharing && b.op == 80 + k && !ui.len);
        if (k==2) {
            click(Back);
            assert(ui.serialLive && ui.page==Home);
            click(ToolFirst+1);
            click(622);
            assert(ui.page==Sharing);
            click(Stop);
            assert(!ui.serialLive && ui.page==Usb && b.op==95);
            continue;
        }
        click(Stop);
        if(k==0){
            assert(!ui.adbLive && ui.netFd==startup[0]);
            ui.stopNetwork();b.parallel=false;
            close(startup[0]);close(startup[1]);b.fd=-1;
        }
        assert(ui.sessionLive && ui.page == Home && b.auth);
    }
    ui.screenLock();
    assert(!b.auth && !ui.sessionLive);
    ui.login = false;
    ui.wake(true);
    ui.go(Usb);
    click(622);
    click(UsbTab);
    assert(ui.page == Usb && ui.usbTab == 0);
    click(622);
    click(636);
    assert(ui.page == Auth && ui.request == 82);
    click(Back);
    ui.plan.selected = 10;
    ui.endSession();
    ui.login = false;
    ui.go(Home);
    int server[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, server) == 0);
    b.fd = server[0];
    {
        UI probe(p,&b);
        probe.serialLive=true;
        probe.go(Home);
        assert(probe.dispatchService({"wifi","on"}).find("serial owner")!=string::npos);
        b.auth=true;
        probe.go(Manager);
        probe.fileQueue=true;
        assert(probe.dispatchService({"wifi","on"}).starts_with("error:"));
        probe.fileQueue=false;
        probe.clip="home/file";
        assert(probe.dispatchService({"wifi","on"}).starts_with("error:"));
        probe.clip.clear();
        assert(probe.dispatchService({"wifi","on"}).starts_with("starting"));
        assert(probe.page==Home);
        assert(b.op==103 && probe.serialLive && probe.netFd==server[0]);
        probe.netFd=-1;
        b.auth=false;
    }
    click(ToolFirst + 1);
    click(OpenNetwork, false);
    assert(ui.page == Usb);
    click(OpenNetwork);
    assert(ui.page == Auth && ui.request == Online && b.op == 71);
    ui.append("demo");
    click(Unlock);
    assert(ui.page == Network && ui.netFd == server[0]);
    assert(ui.netBusy == -1);
    click(Back);
    assert(ui.page==Home && ui.netFd==server[0]);
    click(ToolFirst+1);
    click(OpenNetwork);
    assert(ui.page==Network && ui.netBusy==-1);
    assert(write(server[1], "\0", 1) == 1);
    ui.netRead();
    char message[256];
    assert(read(server[1], message, 3) == 3 && message[0] == 2);
    assert(write(server[1], "\0\0\0", 3) == 3);
    ui.netRead();
    assert(ui.netBusy == 0);
    click(Back);
    click(ToolFirst+1);
    click(622);
    click(636);
    assert(ui.page==Sharing && ui.serialLive && ui.netFd==server[0]);
    assert(ui.dispatchService({"status"}).find("serial")!=string::npos);
    assert(ui.dispatchService({"status","--json"}).starts_with("{\"serial\":true"));
    assert(ui.dispatchService({"test","display"}).starts_with("tap"));
    ui.tap(100,100,true,false);assert(ui.colorTest==0);
    for(int i=0;i<5;i++){assert(ui.colorTest==i);ui.tap(100,100,true,true);}
    assert(ui.colorTest==-1);
    ui.go(Confirm);ui.request=UI::ToolReview;ui.reviewCommand="repair\tdesktop\tCONFIRM";
    ui.reviewAfter=Clock::now()+seconds(2);
    assert(ui.dispatchService({"partition","list"}).starts_with("error:"));
    ui.touchPress=true;ui.press(Accept);assert(ui.page==Confirm);
    ui.reviewAfter={};ui.touchPress=false;ui.press(Accept);assert(ui.page==Confirm);
    ui.press(Back);assert(ui.page==Home && ui.reviewCommand.empty());
    ui.request=82;ui.go(Sharing);
    assert(ui.dispatchService({"display","rotate","90"})=="ok" && ui.pendingRotation==1);
    assert(ui.dispatchService({"display","rotate","auto"})=="ok" && !ui.locked);
    assert(ui.dispatchService({"display","scale","2.5"})=="ok" && ui.scale==10);
    assert(ui.dispatchService({"display","brightness","4"}).starts_with("error:"));
    assert(ui.dispatchService({"display","brightness","101"}).starts_with("error:"));
    for(auto t: UI::timeouts) {assert(ui.dispatchService({"display","timeout",to_string(t)})=="ok");assert(ui.screenSeconds==t);}
    assert(ui.dispatchService({"display","timeout","-1"}).starts_with("error:"));
    ui.screenSeconds=60;
    for(int tab=0;tab<8;tab++)if(tab!=5){ui.settingsOpen(tab);assert(ui.page==Settings && ui.netFd==server[0]);}
    ui.go(Sharing);
    assert(ui.dispatchService({"update","apply"}).starts_with("error:"));
    assert(ui.dispatchService({"wifi","scan"}).starts_with("queued"));
    assert(read(server[1],message,3)==3 && message[0]==2);
    assert(write(server[1],"\0\0\0",3)==3);ui.netRead();
    assert(ui.dispatchService({"result"}).starts_with("completed"));
    assert(ui.dispatchService({"firmware","list"}).find("OS3.0.304.0.WOZMIXM")!=string::npos);
    assert(ui.dispatchService({"firmware","status"})=="idle");
    assert(ui.dispatchService({"firmware","stage","bogus","CONFIRM"}).starts_with("error:"));
    assert(ui.dispatchService({"wifi","forget","bad"}).starts_with("error:"));
    assert(ui.dispatchService({"backup","snapshot"}).starts_with("error:"));
    assert(ui.dispatchService({"services","status"}).find("safety")!=string::npos);
    assert(ui.dispatchService({"wifi","off"}).starts_with("queued"));
    assert(read(server[1],message,3)==3 && message[0]==71);
    assert(write(server[1],"\0\0\0",3)==3); ui.netRead();
    assert(ui.offlineFiles && ui.netFd==server[0] && ui.serialLive);
    assert(ui.dispatchService({"wifi","status"})=="off");
    assert(ui.dispatchService({"wifi","scan"}).starts_with("error:"));
    assert(ui.dispatchService({"wifi","on"}).starts_with("queued"));
    assert(read(server[1],message,3)==3 && message[0]==70);
    assert(write(server[1],"\0\0\0",3)==3); ui.netRead();
    assert(read(server[1],message,3)==3 && message[0]==2);
    assert(write(server[1],"\0\0\0",3)==3); ui.netRead();
    assert(!ui.offlineFiles && ui.netBusy==0);
    assert(ui.dispatchService({"check","packages"}).starts_with("queued"));
    assert(read(server[1],message,3)==3 && message[0]==14);
    ui.go(Network);ui.press(ToHome);
    assert(ui.page==Home && ui.netBusy==14 && ui.serialLive);
    assert(ui.dispatchService({"services","stop"}).starts_with("error:"));
    assert(write(server[1],"\0\2\0OK",5)==5); ui.netRead();
    assert(ui.dispatchService({"result"})=="completed: OK");
    b.parallel=b.touched=b.auth=true;
    assert(ui.dispatchService({"files","hash","home/Test"}).starts_with("queued") && b.op==13);
    assert(ui.dispatchService({"job","files"}).starts_with("done"));
    assert(ui.dispatchService({"files","find","home","Test"}).starts_with("queued") && b.op==12);
    assert(ui.dispatchService({"job","files"}).starts_with("done"));
    assert(ui.dispatchService({"backup","restore-file","ID","x|q","home/file","CONFIRM","key"}).starts_with("error:"));
    ui.go(Home);ui.touchPress=true;ui.begin(FileAuth,Manager);
    assert(ui.page==Manager && ui.netFd==server[0] && ui.serialLive);
    b.parallel=b.auth=false;
    ui.go(Sharing);ui.request=82;
    click(Back);
    click(ToolFirst+1);
    click(OpenSsh);
    assert(ui.page==Network && ui.netTab==3 && !ui.netBusy);
    click(731,false);
    assert(!ui.netBusy);
    click(731);
    assert(ui.netBusy==17);
    assert(read(server[1],message,83)==83 && message[0]==17);
    assert(write(server[1],"\0\0\0",3)==3);
    ui.netRead();
    click(Back);
    click(ToolFirst+1);
    click(622);
    click(Stop);
    assert(!ui.serialLive && ui.netFd==server[0]);
    click(OpenSsh);
    click(733,false);
    assert(ui.page==Network && !ui.netBusy);
    click(733);
    assert(ui.page==NetConfirm && ui.netChoice==19);
    click(NetApply,false);
    assert(!ui.netBusy);
    click(NetApply);
    auto sshReply=[&](int op,string data){
        assert(ui.netBusy==op && read(server[1],message,3)==3 && message[0]==op);
        string bytes{char(0),char(data.size()),char(0)};
        bytes+=data;
        assert(write(server[1],bytes.data(),bytes.size())==ssize_t(bytes.size()));
        ui.netRead();
        assert(!ui.netBusy);
    };
    sshReply(19,"1\tdemo\t192.0.2.1\t22\tSHA256:test");
    assert(ui.remoteInfo.size()==5 && ui.remoteInfo[0]=="1");
    click(NetSsh);
    assert(ui.netChoice==6);
    click(NetApply);
    sshReply(6,"0\tdemo\t192.0.2.1\t22\tSHA256:test");
    assert(ui.remoteInfo.size()==5 && ui.remoteInfo[0]=="0");
    click(NetStop);
    sshReply(7,"");
    assert(ui.remoteInfo.empty());
    click(Back);
    click(ToolFirst+1);
    ui.netExample();
    click(OpenNetwork);
    assert(ui.page==Network && ui.netTab==0 && !ui.netBusy);
    {
        click(NetTab + 1);
        click(579);assert(ui.onlineStep==0);
        click(586);click(589);assert(ui.choiceLabel(2)=="GNOME");click(586);click(590);assert(ui.mobileInstall());
        click(583);click(584);click(583);click(588);assert(ui.onlineChoice[4]);click(584);click(581);assert(!ui.onlineChoice[4]);click(583);click(583);assert(ui.onlineStep==3);
        assert(!ui.validAccount("root") && !ui.validAccount("../test"));
        click(582);ui.append("demo");click(Unlock);assert(ui.onlineUser=="demo");
        click(583);assert(ui.onlineStep==4);
        for(int j=0;j<4;++j)click(580);
        click(581);assert(!ui.mobileInstall() && ui.onlineUser.empty());
        click(583);click(583);click(583);assert(ui.onlineStep==4);
        for(int j=0;j<4;++j){click(580);}assert(ui.onlineStep==-1);
        click(563);
        click(573);
        assert(ui.wizardMatches().size() == 1);
        click(572);
        assert(ui.wizardMatches().size() == 2);
        click(571);
        click(567);
        assert(ui.page == NetConfirm && ui.netChoice == 5);
        click(Back);
        assert(ui.page == Network);
        auto respond = [&](int op, const string &arg, const string &value) {
            assert(ui.netBusy == op);
            int n = read(server[1], message, sizeof(message));
            assert(n == int(arg.size()) + 3 && message[0] == op &&
                   string(message + 3, n - 3) == arg);
            string packet{char(0), char(value.size()), char(value.size() >> 8)};
            packet += value;
            assert(write(server[1], packet.data(), packet.size()) == ssize_t(packet.size()));
            ui.netRead();
            assert(ui.netBusy == 0);
        };
        const string sum(64, 'a');
        ui.netLog = {"/var/lib/uke-recovery/downloads/test.zip"};
        click(578);
        respond(22, "D:test.zip", "checksum\t" + sum);
        ui.draw();
        for (auto hit : ui.buttons)
            assert(hit.id != 570);
        click(571);
        click(561);
        respond(20, "", "D:sideload.zip\tsideload.zip\t12345678\tASC\n");
        click(567);
        respond(22, "D:sideload.zip", "unsigned\t" + sum);
        ui.draw();
        for (auto hit : ui.buttons)
            assert(hit.id != 570);
        click(571);
        click(567);
        respond(22, "D:sideload.zip",
                "ready\t" + sum +
                    "\tFedora 45 · kde · fish · ext4 · 7.3.0-3\tuserdata\t4096\t8192");
        click(570, false);
        assert(ui.netBusy == 0);
        click(570);
        respond(23, sum + ":D:sideload.zip", "/var/lib/uke-recovery/downloads/" + sum);
        ui.draw();
        for (auto hit : ui.buttons)
            assert(hit.id != 570);
        click(571);
        click(562);
        respond(21, "", "U:test.zip\ttest.zip\t12345678\tASC\n");
        assert(ui.wizardSource == 2);
        click(NetTab);
        puts("PASS wizard preview, filters, USB, local, trust and touch checks");

        click(640);
        respond(65, "", "00112233-4455-6677-8899-aabbccddeeff\tStudio\ta\n");
        click(647);
        click(648);
        ui.append("10.0.0.2/24");
        click(Unlock);
        click(651, false);
        assert(ui.netBusy == 0);
        click(651);
        respond(69, "00112233-4455-6677-8899-aabbccddeeff|10.0.0.2/24||", "");
        click(641);
        ui.append("hidden");
        click(Unlock);
        click(642);
        ui.append("test pass");
        click(Unlock);
        respond(66, "006hiddentest pass", "");
        assert(!ui.len && ui.pass[0] == 0);
        click(NetTab + 5);
        click(682);
        respond(15, "", "FAIL\nKernel");
        click(683);
        click(684, false);
        assert(ui.netBusy == 0);
        click(684);
        respond(16, "", "OK\nKernel");
        click(NetTab);
    }
    click(NetRow);
    assert(ui.page == WifiKey && !ui.len);
    ui.append("not-a-real-key");
    click(NetSave);
    assert(ui.netSave);
    click(Back);
    assert(ui.page == Network && !ui.len && !ui.pass[0]);
    click(NetRow);
    ui.append("example wifi pass");
    click(NetSave);
    click(Unlock);
    assert(ui.page == Network && !ui.len && !ui.pass[0] && ui.netBusy == 3);
    assert(read(server[1], message, sizeof(message)) == 38 && message[0] == 3 && message[3] == '1');
    assert(write(server[1], "\1\0\0", 3) == 3);
    ui.netRead();
    assert(ui.netFailed);
    click(NetTab + 2);
    click(NetUpgrade);
    assert(ui.page == NetConfirm && ui.netChoice == 11);
    click(NetApply);
    assert(ui.netBusy == 11);
    assert(read(server[1], message, 3) == 3 && message[0] == 11);
    ui.screenLock();
    ui.press(Back);
    ui.press(ToHome);
    assert(ui.page == Network && ui.netBusy == 11 && ui.jobLocked);
    ui.draw();
    assert(ui.buttons.empty());
    assert(write(server[1], "\0\0\0", 3) == 3);
    ui.netRead();
    assert(ui.netBusy == 0);
    ui.screenLock();
    assert(ui.netFd == -1 && ui.aps.empty() && ui.assets.empty());
    ui.wake(true);
    click(ToolFirst + 5);
    click(OpenDnf);
    assert(ui.page == Auth && ui.request == Online && b.op == 71);
    ui.append("demo");
    click(Unlock);
    assert(ui.page == Network && ui.netTab == 2);
    ui.screenLock();
    close(server[0]);
    close(server[1]);
    b.fd = -1;
    {
        int fds[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
        ui.netFd = fds[0];
        auto sent = [&](int op, string body) {
            std::array<char, 515> a{};
            auto n = recv(fds[1], a.data(), a.size(), MSG_DONTWAIT);
            assert(n == int(body.size()) + 3 && a[0] == op && string(a.data() + 3, n - 3) == body &&
                   !ui.len && !ui.pass[0]);
        };
        auto reply = [&](string body) {
            unsigned char h[] = {0, static_cast<unsigned char>(body.size()),
                                 static_cast<unsigned char>(body.size() >> 8)};
            assert(write(fds[1], h, 3) == 3 &&
                   write(fds[1], body.data(), body.size()) == ssize_t(body.size()));
            ui.netRead();
        };
        for (bool tr : {false, true})
            for (int r : {0, 1})
                for (int scale : {6, 12}) {
                    p.rotate(r);
                    ui.scale = scale;
                    ui.tr = tr;
                    ui.netTab = 4;
                    ui.go(Network);
                    ui.vaultClear();
                    click(UI::VSsh);
                    click(UI::VDelta);
                    assert(ui.page == WifiKey);
                    ui.append("demo@host");
                    click(Unlock);
                    assert(ui.page == WifiKey && !ui.len);
                    ui.append("short");
                    click(Unlock);
                    assert(ui.error);
                    ui.wipe();
                    ui.append("example secret");
                    click(Unlock);
                    sent(44, "demo@host|example secret");
                    reply("bfe2d94d-9729-4a41-b1c4-3c55eabbc8f7 0123456789abcdef\n");
                    click(UI::VDone);
                    click(UI::VFiles);
                    sent(45, "");
                    reply("USB:archive.zip");
                    click(UI::VRow);
                    sent(46, "USB:archive.zip");
                    reply("1\t42\n42\tdemo");
                    click(UI::VExtract);
                    click(UI::VApply, false);
                    assert(ui.netBusy == 0);
                    click(UI::VApply);
                    sent(47, "USB:archive.zip");
                    reply("/home/demo/Uke-test");
                    click(UI::VDone);
                    click(UI::VClean);
                    sent(40, "");
                    reply("42\t0\t0\t42");
                    click(UI::VApply);
                    sent(49, "");
                    reply("23");
                    click(UI::VDone);
                    click(UI::VSnap);
                    sent(50, "");
                    reply("");
                    click(UI::VNew);
                    click(UI::VApply);
                    sent(51, "");
                    reply("snapshot");
                    click(UI::VDone);
                    click(UI::VUsb);
                    click(UI::VFull);
                    ui.append("fake entry key");
                    click(Unlock);
                    sent(41, "|fake entry key");
                    reply("abc 123\n");
                    click(UI::VDone);
                    // Partial selections use independent heads. Legacy all-files frames stay unchanged.
                    click(UI::VUsb);click(UI::VRoot+1);
                    click(UI::VEstimate);sent(57,"@13:");
                    reply("source_bytes=100 full_with_reserve_estimate=150 usb_free=200");
                    assert(ui.vaultView==UI::VEstimateView&&ui.vaultRows[0]=="100 B");
                    click(UI::VDone);click(UI::VFull);
                    ui.append("example secret");click(Unlock);
                    sent(41,"@13|example secret");reply("abc 123\n");click(UI::VDone);
                    auto history=[&]{
                        click(UI::VUsb);click(UI::VRoot+1);click(UI::VGenerations);sent(59,"@13:");
                        reply("bfe2d94d-9729-4a41-b1c4-3c55eabbc8f7\n0448d56c-0a4c-4b7f-9eaa-0ee503860f3e");
                        click(UI::VRow);
                        assert(ui.vaultId=="0448d56c-0a4c-4b7f-9eaa-0ee503860f3e");
                    };
                    history();click(UI::VVerify);sent(53,"@13:"+ui.vaultId);reply("verified");click(UI::VDone);
                    history();click(UI::VDifference);click(UI::VRow+1);
                    ui.append("example secret");click(Unlock);
                    sent(54,"@13:"+ui.vaultId+"|bfe2d94d-9729-4a41-b1c4-3c55eabbc8f7|example secret");
                    reply("Regular home files\nchanged\t10\tfile\n");
                    assert(ui.vaultView==UI::VDiff&&ui.vaultRows.size()==1);
                    ui.vaultClear();
                    history();click(UI::VBrowse);
                    ui.append("example secret");click(Unlock);
                    sent(55,"@13:"+ui.vaultId+"|example secret");
                    reply("Regular home files\nfile\t10\tDocuments/test\n");click(UI::VRow);
                    assert(ui.vaultPathInput);
                    ui.wipe();ui.append("home/../bad");click(Unlock);assert(ui.error&&ui.vaultPathInput);
                    ui.wipe();ui.append("home/test");click(Unlock);assert(ui.vaultView==UI::VConfirm);
                    click(UI::VApply,false);assert(ui.page==Network&&!ui.netBusy);
                    click(UI::VApply);ui.append("example secret");click(Unlock);
                    sent(56,"@13:"+ui.vaultId+"|Documents/test|home/test|example secret");
                    reply("Restored home/test SHA256 abc");click(UI::VDone);
                    click(UI::VUsb);click(UI::VRoot+1);click(UI::VResume);
                    ui.append("example secret");click(Unlock);
                    sent(58,"@13|example secret");reply("abc 123\n");click(UI::VDone);
                }

        close(fds[0]);
        close(fds[1]);
        ui.netClear();
        ui.touchPress = false;
        ui.tr = true;
        ui.scale = 10;
        p.rotate(0);
    }
    {
        UI lab(p,nullptr);
        lab.tr=true;
        lab.go(Monitor);
        UI::Counters s{};
        auto t=Clock::now();
        s[0]=8192;s[1]=2048;s[9]=4096;s[12]=100;s[13]=20;
        lab.pushSample(s,t);
        assert(lab.cpuBusy[0]==-1 && lab.samples.back()[0]==75);
        s[12]+=200;s[13]+=80;s[9]+=1024;
        lab.pushSample(s,t+seconds(2));
        assert(lab.cpuBusy[0]==40 && lab.readRate==512);
        lab.press(3123);assert(lab.pauseMonitor);
        lab.go(PartitionMap);
        lab.drives={"/dev/sdz"};
        assert(lab.parseDrive("268435456 512 1 7\n0 2048 131071 1 63 -\n1 131072 262143 64 64 Data\n"));
        lab.press(3136);assert(lab.plannedMiB==62);
        lab.press(3135);assert(lab.extent==1);
        lab.press(3146);assert(lab.diskPending.empty());
        lab.diskPending="delete /dev/sdz 1";lab.diskMessage="Test";
        lab.press(3141);assert(!lab.diskPending.empty());
        lab.press(Back);assert(lab.diskPending.empty());
        int count=0;
        for(int rotation=0;rotation<4;rotation++)for(int zoom=6;zoom<=12;zoom++){
            p.rotate(rotation);lab.scale=zoom;
            auto check=[&]{
                lab.draw();
                for(auto &k:lab.buttons)assert(k.x>=0&&k.y>=0&&k.w>0&&k.h>0&&
                    k.x+k.w<=lab.W&&k.y+k.h<=lab.H);
                ++count;
            };
            lab.go(PartitionMap);lab.drives={"/dev/sdz"};
            assert(lab.parseDrive("268435456 512 1 7\n0 2048 131071 1 63 -\n1 131072 262143 64 64 Data\n"));check();
            lab.go(PartitionMap);lab.drives={"/dev/sdz"};
            assert(lab.parseDrive("268435456 512 1 7 1\n0 2048 131071 1 63 -\n1 131072 262143 64 64 Data 1 191 1\n0 262144 524254 128 127 -\n"));
            assert(lab.extent==1&&lab.diskUndo==1&&lab.extents[1].canFormat);check();
            lab.press(3137);assert(lab.plannedMiB==65);
            lab.diskSize(4096);assert(lab.plannedMiB==191);check();
            lab.press(UI::DiskFormat);lab.press(UI::DiskRemove);lab.press(UI::DiskUndo);assert(lab.diskPending.empty());
            lab.press(UI::DiskRename);lab.press(UI::DiskShift);lab.press(UI::DiskLetter);assert(lab.diskName=="A");check();
            lab.press(UI::DiskErase);assert(lab.diskName.empty());lab.press(Back);assert(!lab.diskNaming);
            lab.press(UI::DiskTools);check();lab.press(Back);
            lab.press(3134);lab.press(UI::DiskStart);lab.diskSize(15);assert(lab.plannedStart==15&&lab.plannedMiB==49);check();
            lab.diskPending="ext4 /dev/sdz 1";lab.diskMessage="Format test";check();
            lab.press(3141);assert(!lab.diskPending.empty());lab.press(Back);
            lab.diskMessage="a\nb\nc\nd\ne\nf";check();lab.press(UI::DiskNext);assert(lab.diskOffset==5);check();
            lab.go(Monitor);lab.press(3126);check();lab.press(3245);assert(lab.memCodec==1);lab.memoryPending=3246;check();
            lab.press(3251);lab.ram[9]=1;check();lab.ram[9]=2;check();
            lab.go(Monitor);for(int i=0;i<3;i++){lab.press(3120+i);check();}
            lab.go(Network);lab.netTab=5;
            for(int i=0;i<3;i++){lab.checkGroup=i;check();}
            lab.go(Terminal);lab.request=Shell;check();
            assert(lab.keyboardVisible());lab.press(3100);check();assert(!lab.keyboardVisible());
            lab.go(Auth);assert(lab.keyboardVisible());check();
        }
        printf("PASS %d monitor, partition, repair and keyboard views\n",count);
        p.rotate(0);
    }
    {
        UI dir(p,nullptr);dir.go(Home);
        for(auto code:{"en","ar","he","fa","ug","tr"}){
            assert(dir.setLocale(code));dir.draw();
            auto x=[&](int id){for(auto &v:dir.buttons)if(v.id==id)return v.x;return -1;};
            assert(x(ToolFirst)>=0&&x(ToolFirst+1)>=0);
            assert((x(ToolFirst)>x(ToolFirst+1))==dir.rightToLeft());
            assert((x(Reboot)<x(ScreenLock))==dir.rightToLeft());
        }
    }
    ui.netExample();
    ui.plan.selected = 10;
    int views = 0;
    for (int rot = 0; rot < 2; rot++)
        for (int z = 6; z <= 12; z++) {
            p.rotate(rot);
            ui.scale = z;
            for (int i = 0; i < 27 + 8 + 15 + 5 + 6 + 5; ++i) {
                ui.go(i < 27 ? Page(i) : i < 35 ? Settings : i < 50 ? Planner : Diagnostics);
                ui.settingsTab = i >= 27 && i < 35 ? i - 27 : 0;
                ui.plan.screen = UI::PlanPage(UI::PMenu + (i >= 35 && i < 50 ? i - 35 : 0));
                ui.logTab = i >= 50 ? i - 50 : 0;
                if (i >= 61 && i < 65) {
                    ui.openSection(array{2, 5, 6, 7}[i - 61]);
                } else if (i == 65) {
                    ui.logTab = 5;
                } else if (i >= 55) {
                    ui.go(i == 59 ? WifiKey : i == 60 ? NetConfirm : Network);
                    ui.netTab = (i - 55) % 4;
                    ui.netChoice = 11;
                }
                ui.draw();
                views++;
                for (auto &v : ui.buttons) {
                    assert(v.x >= 0 && v.x + v.w <= ui.W && v.y >= 0 && v.y + v.h <= ui.H &&
                           v.w > 0 && v.h > 0);
                    for (auto &w : ui.buttons)
                        if (&v != &w)
                            assert(!v.hit(w.x + w.w / 2, w.y + w.h / 2));
                }
            }
        }
#include "grafit_raw_test.hpp"
    printf("PASS %d native views, authentication, lock, copy, mode, backup, "
           "keyboard, touch guards\n",
           views);
}
