// SPDX-License-Identifier: MIT
// Included by the Recovery install wizard. Values on the wire are indices,
// never paths, commands, passwords, package names or repository addresses.
int onlineStep=-1, onlineProgress=0, onlinePackages=0;
array<int,12> onlineChoice{};
string onlineResult, onlineUser;
static constexpr int OnlineUser=3210;
static constexpr int FirstUser=3211, FirstPass=3212, FirstRepeat=3213;
static constexpr const char *onlineValues[12][14]={
    {"Rawhide","45"},
    {"Stable","Dev"},
    {"KDE Plasma","GNOME","Plasma Mobile"},
    {"Bash","Fish","Zsh"},
    {},
    {"TR","US","GB","DE","FR","ES","IT","BR","EG","RU","JP","CN","KR"},
    {"Europe/Istanbul","UTC","Europe/London","Europe/Berlin","Europe/Paris","America/New_York","America/Los_Angeles","America/Sao_Paulo","Africa/Cairo","Europe/Moscow","Asia/Tokyo","Asia/Shanghai","Asia/Seoul"},
    {"DD.MM.YYYY · 24 h","MM/DD/YYYY · 12 h","YYYY-MM-DD · 24 h","DD/MM/YYYY · 24 h"},
    {"LinuxOnly","Linux + Android","LinuxOnlyAB"},
    {"ext4","Btrfs","F2FS","XFS","ZFS"},
    {"Off","LUKS2"},
    {"Auto","4 GiB","8 GiB","16 GiB","Off"}
};
void onlineReset(){
    onlineStep=-1;onlinePick=-1;onlineOffset=0;onlineProgress=0;onlineChoice={};onlineResult.clear();
    explicit_bzero(onlineUser.data(),onlineUser.size());onlineUser.clear();
}
int effectiveChoice(int k)const{
    if(onlineChoice[k])return onlineChoice[k]-1;
    if(k==4){for(int i=0;i<int(size(i18n::locales));++i)if(i18n::locales[i].code==localeCode())return i;return 0;}
    if(k>=5&&k<=7)return tr?0:1;
    return 0;
}
int onlinePick=-1,onlineOffset=0;
static constexpr int onlinePageSize=12;
int onlineCount(int k)const{
    if(k==4)return int(size(i18n::locales));
    int n=0;while(n<14&&onlineValues[k][n])++n;
    return n;
}
string onlineName(int k,int index)const{
    if(k==4)return string(i18n::locales[index].lookup("Language name"));
    string value=onlineValues[k][index];
    if(value=="Off")value=L("Kapalı","Off");
    if(value=="Auto")value=L("Düzene göre","By layout");
    return value;
}
string choiceLabel(int k)const{return onlineName(k,effectiveChoice(k));}
void onlineSelect(int id){
    int k=onlinePick,n=onlineCount(k);
    int pages=(n+onlinePageSize-1)/onlinePageSize;
    if(id==582||id==583){
        onlineOffset=(onlineOffset+(id==582?pages-1:1))%pages;
        return;
    }
    int i=onlinePageSize*onlineOffset+id-588;
    if(id==581)onlineChoice[k]=0;
    else if(id>=588&&id<=599&&i>=0&&i<n)onlineChoice[k]=i+1;
    else return;
    onlinePick=-1;
    if(!mobileInstall())onlineUser.clear();
}
void onlinePicker(const string &title){
    int k=onlinePick,n=onlineCount(k),gap=u(7);
    int pages=(n+onlinePageSize-1)/onlinePageSize;
    label(band(12,9),title+" · "+to_string(onlineOffset+1)+"/"+to_string(pages),20,fg,1);
    int cols=vertical?2:3,rows=onlinePageSize/cols;
    auto grid=band(24,55);
    for(int j=0;j<onlinePageSize;++j){
        int i=onlinePageSize*onlineOffset+j;
        if(i>=n)break;
        chip(grid.cell(j%cols,j/cols,cols,rows,gap),588+j,onlineName(k,i),onlineChoice[k]==i+1);
    }
    auto nav=band(83,13);
    chip(nav.cell(0,0,4,1,gap),580,L("Geri","Back"));
    chip(nav.cell(1,0,4,1,gap),581,L("Varsayılan","Default"),!onlineChoice[k]);
    if(pages>1){
        chip(nav.cell(2,0,4,1,gap),582,"←");
        chip(nav.cell(3,0,4,1,gap),583,"→");
    }
}
bool mobileInstall()const{return effectiveChoice(2)==2;}
bool onlineBack(){
    if(onlineStep<0)return false;
    if(netBusy)return true;
    if(onlinePick>=0){onlinePick=-1;return true;}
    if(!onlineStep){onlineReset();return true;}
    --onlineStep;
    if(onlineStep==3&&!mobileInstall())--onlineStep;
    onlineResult.clear();onlineProgress=0;
    return true;
}
string onlineRequest()const{
    string arg="v1";
    for(int i=0;i<12;i++)arg+=" "+to_string(effectiveChoice(i));
    return arg;
}
bool validAccount(string_view s)const{
    if(s.empty()||s.size()>31||s.front()<'a'||s.front()>'z')return false;
    for(char c:s)if(!(c>='a'&&c<='z')&&!(c>='0'&&c<='9')&&c!='-'&&c!='_')return false;
    for(auto reserved:{"root","bin","wheel","daemon","recovery","nobody","systemd","sshd","dbus"})
        if(s==reserved)return false;
    return true;
}
void onlineAction(int id){
    if(!touchPress||netBusy)return;
    if(onlineStep<0){if(id==579){onlineReset();onlineStep=0;}return;}
    if(id==580){onlineBack();return;}
    if(onlinePick>=0){onlineSelect(id);return;}
    if(id==581&&onlineStep<3){
        for(int i=0;i<4;i++)onlineChoice[onlineStep*4+i]=0;
        if(!mobileInstall())onlineUser.clear();
        return;
    }
    if(id==582&&onlineStep==3&&mobileInstall()){
        request=OnlineUser;error=0;go(Auth);append(onlineUser);return;
    }
    if(id==583){
        if(onlineStep==3&&!validAccount(onlineUser))return;
        if(onlineStep<4){
            onlineStep++;
            if(onlineStep==3&&!mobileInstall())++onlineStep;
        }else if(onlineStep==4){
            onlineProgress=0;onlinePackages=0;onlineResult.clear();onlineStep=5;netSend(24,onlineRequest());
        }
        return;
    }
    if(id>=584&&id<588&&onlineStep<3){
        int k=onlineStep*4+id-584;
        onlinePick=k;onlineOffset=effectiveChoice(k)/onlinePageSize;
    }
}
string onlineStorage()const{
    if(!installation.valid||!installation.verified)return "E_LAYOUT";
    int mode=effectiveChoice(8);
    if((mode==0&&installation.root!="userdata") || (mode==1&&installation.root!="linux") || mode==2)return "E_LAYOUT";
    if(installation.linuxBytes<(uint64_t(16)<<30))return "E_SPACE";
    uint64_t expected[]={0,4,8,16,0};int swap=effectiveChoice(11);
    if(swap&&installation.bytes("linux_swap")!=(expected[swap]<<30))return "E_SWAP";
    if(health.capacity<40||health.powerHealth!="Good")return "E_POWER";
    return {};
}
string onlineReason()const{
    if(onlineResult.starts_with("E_OLDER "))return L("Depodaki çekirdek daha eski. Geri dönüş engellendi.","Older kernel in repository. Downgrade blocked.");
    if(onlineResult=="E_RELEASE")return L("Fedora 45 için imzalı paket kümesi eksik.","Fedora 45 needs a signed package set.");
    if(onlineResult=="E_CHANNEL")return L("Dev için Rawhide seçin.","Select Rawhide for Dev.");
    if(onlineResult=="E_AB")return L("İki bağımsız sistem kökü doğrulanamadı.","Two independent roots have not been qualified.");
    if(onlineResult=="E_ZFS")return L("İmzalı ZFS modülü ve kurtarma desteği gerekli.","Signed ZFS and recovery support required.");
    if(onlineResult=="E_LUKS")return L("Şifreli açılış desteği doğrulanamadı.","Encrypted boot support is unverified.");
    if(onlineResult=="E_VERSION")return L("Çekirdek sürümü okunamadı.","Cannot read running kernel.");
    if(onlineResult=="E_SPACE")return L("Hedef bölüm en az 16 GiB olmalı.","Target requires at least 16 GiB.");
    if(onlineResult=="E_LAYOUT")return L("Mevcut bölüm düzeni uygun değil. Disk planlayıcısını kullanın.","Incompatible layout. Use the disk planner.");
    if(onlineResult=="E_SWAP")return L("Seçilen takas bölümü düzende yok.","Swap partition does not match this layout.");
    if(onlineResult=="E_POWER")return L("Pil sağlığını ve doluluk oranını kontrol edin.","Check battery health and charge.");
    if(onlineResult=="E_NETWORK")return L("Wi-Fi veya internet bağlantısını kontrol edin.","Check Wi-Fi and internet connectivity.");
    if(onlineResult.starts_with("E_PACKAGE "))return L("Seçili masaüstü için Uke paketi eksik.","Missing Uke package for this desktop.");
    if(onlineResult=="E_COPR")return L("Uke COPR deposuna erişilemedi.","Could not reach the Uke COPR repository.");
    if(onlineResult=="E_FEDORA")return L("Fedora deposuna erişilemedi.","Could not reach the Fedora repository.");
    if(onlineResult=="E_ROOT_ACTIVE")return L("Hedef Fedora ağ hizmeti tarafından kullanılıyor. Yazma engellendi.","Network service uses this root. Writes blocked.");
    return L("Denetim tamamlanamadı.","Check could not finish.");
}
void onlineDraw(){
    string keys[]={L("Fedora sürümü","Fedora release"),L("Kanal","Channel"),L("Masaüstü","Desktop"),L("Kabuk","Shell"),
        L("Dil","Language"),L("Bölge","Region"),L("Saat dilimi","Time zone"),L("Tarih ve saat","Date and time"),
        L("Önyükleme","Boot layout"),L("Veri dosya sistemi","Data filesystem"),L("Şifreleme","Encryption"),L("Takas","Swap")};
    if(onlinePick>=0){onlinePicker(keys[onlinePick]);return;}
    string names[]={L("Sistem","System"),L("Dil ve saat","Language and time"),L("Depolama","Storage"),L("Hesap","Account"),
        L("Seçimleri incele","Review choices"),L("Ön denetim","Preflight")};
    int gap=u(8);
    label(band(12,8),L("Çevrimiçi sistem oluştur","Create system online")+" · "+names[onlineStep],21,fg,1);
    int step=onlineStep-(!mobileInstall()&&onlineStep>3),steps=mobileInstall()?6:5;
    auto track=band(21,1);p.rounded(track,u(3),rule);
    track.w=track.w*(step+1)/steps;p.rounded(track,u(3),mint);
    auto row=[&](int n){return band(26,46).cell(0,n,1,4,gap);};
    if(onlineStep<3){
        for(int n=0;n<4;++n){
            int k=onlineStep*4+n;
            auto r=row(n);auto a=r;a.w=r.w*34/100;
            auto d=r;d.x+=a.w;d.w-=a.w;
            label(a,keys[k],17,fg);
            chip(d,584+n,(onlineChoice[k]?"":L("Varsayılan · ","Default · "))+choiceLabel(k),onlineChoice[k]!=0);
        }
        label(band(73,8),onlineStep==2?L("Mevcut düzen · ","Current layout · ")+installation.label(tr):
            L("Değiştirmek için dokun. Varsayılanlar otomatik uygulanır.","Tap to change. Defaults follow the profile."),16,muted,1);
    }else if(onlineStep==3){
        chip(row(0),582,onlineUser.empty()?L("Kullanıcı adı seç","Choose username"):onlineUser,true);
        paragraphs(band(40,34),L("Plasma Mobile ilk açılışta hesap oluşturmaz. Yönetici parolası yalnızca kurulum sırasında tablette girilir.","Plasma Mobile needs a local account. Enter its password on the tablet only during installation."),18,fg);
    }else if(onlineStep==4){
        for(int n=0;n<4;n++){
            string rowText;
            for(int k=3*n;k<3*n+3;k++)rowText+=(k%3?" · ":"")+choiceLabel(k);
            label(row(n),rowText,18,fg,1);
        }
        label(band(73,8),mobileInstall()?onlineUser:L("Hesap ilk açılışta oluşturulur.","Create your account at first boot."),17,muted,1);
    }else{
        string checks[]={L("Profil","Profile"),"Wi-Fi","Fedora Rawhide","Uke COPR",to_string(onlinePackages)+L(" paket · Uke denetimi"," packages · Uke check"),L("Depolama","Storage")};
        for(int i=0;i<6;i++){
            bool done=i<onlineProgress;
            label(band(24+i*6,6),(done?"✓  ":"")+checks[i],16,done?mint:muted,1);
        }
        auto bar=band(61,1);p.rounded(bar,u(3),rule);
        if(onlineProgress){bar.w=bar.w*onlineProgress/6;p.rounded(bar,u(3),mint);}
        if(!netBusy)paragraphs(band(65,17),onlineResult+" · "+onlineReason(),17,red);
    }
    if(netBusy)return;
    auto nav=band(84,13);
    chip(nav.cell(0,0,3,1,gap),580,L("Geri","Back"));
    if(onlineStep<3)chip(nav.cell(1,0,3,1,gap),581,L("Varsayılanlar","Defaults"));
    if(onlineStep<5)chip(nav.cell(2,0,3,1,gap),onlineStep==3&&onlineUser.empty()?0:583,
        onlineStep==4?L("Yazmadan denetle","Check only"):L("Devam","Continue"),true);
}
