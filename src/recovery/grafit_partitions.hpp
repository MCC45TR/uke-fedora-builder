// SPDX-License-Identifier: MIT
struct Extent{
    int id=0;
    uint64_t first=0,last=0,start=0,size=0;
    string name;
};
vector<string> drives;
vector<Extent> extents;
string diskMessage,diskPending;
int drive=0,extent=0;
uint64_t sectors=0,sector=0,plannedMiB=0,diskseq=0;
bool removable=false;
Clock::time_point diskAfter{};
void clearDisk(){
    diskPending.clear();diskMessage.clear();drives.clear();extents.clear();removable=false;
    drive=extent=0;
}
bool askDisk(const string &cmd,string &result,bool apply=false){
    array<char,32768> data{};
    if(!b||!recovery_disk_panel||toolBusy()||!authenticated()||serialLive||netFd>=0){
        result=L("Yerel yönetici oturumu gerekli. Aktarımları kapatın.","Close transfers and use a local administrator session.");return false;
    }
    int rc=recovery_disk_panel(b,cmd.c_str(),apply,data.data(),data.size());
    result=rc<0?L("Disk yanıtı okunamadı","Disk response unavailable"):data.data();
    return rc==0;
}
void selectExtent(int idx){
    extent=clamp(idx,0,max(0,int(extents.size())-1));
    if(!extents.empty())plannedMiB=extents[extent].size;
}
bool parseDrive(const string &reply){
    istringstream stream(reply);
    uint64_t bytes=0;
    if(!(stream>>bytes>>sector>>removable>>diskseq)||!sector||!bytes)return false;
    sectors=bytes/sector;
    Extent e;
    while(stream>>e.id>>e.first>>e.last>>e.start>>e.size>>e.name){
        if(e.last>=sectors||e.last<e.first||extents.size()>=257)return false;
        extents.push_back(e);
    }
    selectExtent(0);return !extents.empty();
}
void scanDrives(bool refresh){
    string result;
    extents.clear();diskPending.clear();diskMessage.clear();removable=false;
    if(refresh){
        drives.clear();drive=0;
        if(!askDisk("list",result)){diskMessage=result;return;}
        istringstream list(result);string row;
        while(getline(list,row)){
            auto dev=row.substr(0,row.find(' '));
            if(dev.starts_with("/dev/sd"))drives.push_back(dev);
        }
    }
    if(drives.empty()){diskMessage=L("Disk bulunamadı","No disks");return;}
    if(!askDisk("view "+drives[drive],result)||!parseDrive(result)){diskMessage=result;extents.clear();}
}
void diskDraw(){
    heading(L("Bölüm yöneticisi","Partition manager"));
    auto a=content();
    auto band=[&](int y,int h){return Rect{a.x,a.y+a.h*y/100,a.w,a.h*h/100};};
    if(!diskMessage.empty()){
        bool confirm=!diskPending.empty();
        card(band(2,19),0,confirm?L("GPT değişikliği · Veri kaybı riski","GPT change · Data loss risk"):L("Disk raporu","Disk report"),
             drives.empty()?"":drives[drive],artwork::storage);
        paragraphs(band(24,54),diskMessage,18,confirm?red:fg);
        chip(band(82,16).cell(0,0,2,1,u(8)),3140,L("Kapat","Close"));
        if(confirm)chip(band(82,16).cell(1,0,2,1,u(8)),3141,L("Dokunarak uygula","Touch to apply"),Clock::now()>=diskAfter);
        else chip(band(82,16).cell(1,0,2,1,u(8)),3132,L("Tara","Scan"));
        return;
    }
    chip(band(0,12).cell(0,0,4,1,u(6)),3131,"‹");
    label(band(0,12),drives.empty()?"—":drives[drive]+" · "+compactBytes(sectors*sector)+(removable?" USB":" RO"),19,fg,1);
    chip(band(0,12).cell(3,0,4,1,u(6)),3133,"›");
    if(extents.empty())return;
    auto graph=band(15,13);
    panel(graph,rule);
    for(int i=0;i<int(extents.size());++i){
        auto &e=extents[i];
        int l=int(double(e.first)*graph.w/sectors),r=int(double(e.last+1)*graph.w/sectors);
        if(r<=l)continue;
        p.box(graph.x+l,graph.y+(i==extent?0:u(4)),max(1,r-l-1),max(1,graph.h-(i==extent?0:u(8))),
            i==extent?blue:e.id?mix(cell,accent[i%8],95):rule);
    }
    hit(graph,3144);
    auto &e=extents[extent];
    string key=e.id?"#"+to_string(e.id)+"  "+e.name:L("Boş alan","Unallocated");
    string detail=compactBytes((e.last-e.first+1)*sector)+" · LBA "+to_string(e.first)+"–"+to_string(e.last);
    chip(band(32,17).cell(0,0,6,1),3134,"‹");
    chip(band(32,17).cell(5,0,6,1),3135,"›");
    auto mid=band(31,19).pad(a.w/6+u(6),0);
    label(mid.cell(0,0,1,2),key+"  ·  "+to_string(extent+1)+"/"+to_string(extents.size()),20,fg,1);
    label(mid.cell(0,1,1,2),detail,16,muted,1);
    if(removable&&!e.id&&e.size){
        chip(band(53,13).cell(0,0,5,1),3136,"−");
        chip(band(53,13).cell(4,0,5,1),3137,"+");
        auto size=band(53,13).pad(a.w/5+u(6),0);
        panel(size,cell);hit(size,3145);
        label(size,to_string(plannedMiB)+" / "+to_string(e.size)+" MiB",18,fg,1);
        p.box(size.x,size.y+size.h-u(4),int(double(size.w)*plannedMiB/e.size),u(3),mint);
    }else label(band(53,13),removable?L("Yalnız son kullanılmamış bölümü geri alabilirsiniz","Undo only the last unused creation"):
        L("Salt okunur · GPT","Read only · GPT"),18,muted,1);
    auto keyAt=[&](int i,int id,string title){chip(band(69,30).cell(i%3,i/3,3,2,u(7)),id,title);};
    keyAt(0,3132,L("Yenile","Refresh"));keyAt(1,3138,L("GPT yedekle","Save GPT"));keyAt(2,3139,L("Karşılaştır","Compare"));
    keyAt(3,3142,L("Hizalama","Alignment"));keyAt(4,3143,L("İç düzen","Internal layout"));
    keyAt(5,removable&&(e.id||e.size)?3146:0,e.id?L("Geri al…","Undo…"):L("Oluştur…","Create…"));
}
bool diskPress(int id){
    if(id==3130&&page==SectionMenu){
        if(!toolBusy()&&netFd<0&&!serialLive)begin(FileAuth,PartitionMap);
        else notice(L("Önce bağlantıları kapatın","Close connections first"),Home);
        return true;
    }
    if(page!=PartitionMap)return false;
    if(id==Back&&!diskMessage.empty())id=3140;
    if(id<3131||id>3146)return false;
    if(id==3140){diskPending.clear();diskMessage.clear();if(extents.empty())scanDrives(true);return true;}
    if(id==3132&&diskPending.empty()){scanDrives(true);return true;}
    if(drives.empty())return true;
    if(id==3141){
        if(diskPending.empty()||!touchPress)return true;
        auto cmd=diskPending;auto now=Clock::now();
        if(now<diskAfter)return true;
        diskPending.clear();
        if(now>diskAfter+seconds(43))diskMessage=L("Süre doldu","Expired");
        else askDisk(cmd,diskMessage,true);
        extents.clear();return true;
    }
    if(!diskMessage.empty()||extents.empty())return true;
    auto &e=extents[extent];
    string node=drives[drive];
    switch(id){
    case 3131:case 3133:
        drive=(drive+int(drives.size())+(id==3133?1:-1))%int(drives.size());scanDrives(false);break;
    case 3134:case 3135:selectExtent((extent+int(extents.size())+(id==3135?1:-1))%int(extents.size()));break;
    case 3136:if(plannedMiB>1)--plannedMiB;break;
    case 3137:if(plannedMiB<e.size)++plannedMiB;break;
    case 3138:case 3139:case 3142:
        askDisk(string(id==3138?"backup-gpt ":id==3139?"compare ":"align-check ")+node,diskMessage);break;
    case 3143:if(touchPress){go(Home);press(OpenPlanner);}break;
    case 3144:case 3145:
        for(auto &key:buttons)if(key.id==id&&tapX>=key.x&&key.w>0){
            double f=clamp(double(tapX-key.x)/key.w,0.,1.);
            if(id==3145&&e.size)plannedMiB=clamp(uint64_t(f*e.size+.5),uint64_t(1),e.size);
            else for(int i=0;i<int(extents.size());++i)if(extents[i].last>=uint64_t(f*sectors)){selectExtent(i);break;}
        }
        break;
    case 3146:
        if(touchPress&&removable&&(e.id||plannedMiB)){
            string cmd=e.id?"delete "+node+" "+to_string(e.id):"create "+node+" "+to_string(e.start)+" "+to_string(plannedMiB);
            if(askDisk(cmd,diskMessage)){diskPending=cmd;diskAfter=Clock::now()+seconds(2);}
        }
        break;
    }
    return true;
}
