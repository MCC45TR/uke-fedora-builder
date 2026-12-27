// SPDX-License-Identifier: MIT
// Grafit adapter for the authenticated Rust file worker.
enum BrowserAction {
    ViewList=1200,ViewGrid,ViewColumns,OrderFiles,FindFile,ToggleDot,ReloadFiles,
    MoreActions,OpenPreview,CompressFile,ExtractFile,InspectZip,InstallFile,EncryptFile,
    DecryptFile,WriteImage,UnmountDrive,PreviewUp,PreviewDown,SwitchMenu,CloseMenu,
    SelectTarget,ConfirmImage,MountImage,FirstTarget=1300,FirstPeer=1500,FirstMenu=1600,
    DualPane=3400,OtherPane,AddressBar,SelectFiles,MarkAll,CopyMarked,Analyze,
    DiskUsage,Duplicates,Properties,Checksum,QueuePause,QueueBackground,QueueOpen,FileOptions
};
enum class Overlay { None, Context, Preview, More, Targets, Image, Analysis, Report, Options };
string otherPath,batch,queueName;
vector<Item> otherItems;
set<string> marked;
bool onRight=false,selecting=false,dragging=false,fileQueue=false,paused=false;
int otherOffset=0,finished=0,taskCount=0;
Rect dropZone{};
void resetPanes(){
    if(viewMode==3)viewMode=0;
    otherPath.clear();otherItems.clear();otherOffset=0;onRight=false;
    marked.clear();batch.clear();selecting=false;dragging=false;
}
void activatePane(){
    swap(folder,otherPath);
    swap(unfiltered,otherItems);
    int old=fileOffset;
    onRight=!onRight;
    query.clear();chosen={};closeMenu();marked.clear();selecting=false;
    arrange();
    fileOffset=otherOffset<int(items.size())?otherOffset:0;
    otherOffset=old;
}
void collectBatch(){
    batch.clear();clip.clear();cutting=false;
    for(auto &name:marked)batch+=(batch.empty()?"":"\n")+folder+"/"+name;
    marked.clear();selecting=false;
}
void confirmBatch(const string &target){
    operation=30;jobPath=target;
    taskCount=1+int(count(batch.begin(),batch.end(),'\n'));
    go(FileConfirm);
}
Overlay overlay=Overlay::None;
Clock::time_point heldUntil{},writeAfter{};
int heldId=-1,holdX=0,holdY=0,anchorX=0,anchorY=0;
int viewMode=0,sortMode=0,capacity=9,previewLine=0,targetRow=0,targetOffset=0;
Rect floating{};
bool imageMount=false;
string previewData,query,reviewRange;
vector<string> targets,peers;
vector<Item> unfiltered;
bool filePassword() const {return operation==17||operation==18;}
string fileType(const Item &item) const {
    if(item.dir)return "DIR";
    auto at=item.name.rfind('.');
    if(at==string::npos||!at||at+1==item.name.size())return "FILE";
    string ext=item.name.substr(at+1);
    for(char &c:ext)c=toupper((unsigned char)c);
    return ext;
}
void clearPreview(){
    explicit_bzero(previewData.data(),previewData.size());
    previewData.clear();
    previewLine=0;
}
void closeMenu(){
    overlay=Overlay::None;
    heldUntil={};heldId=-1;dragging=false;
    targets.clear();reviewRange.clear();
    clearPreview();focus=false;selection=0;dirty=true;
}
void arrange(){
    items.clear();fileOffset=0;
    auto lower=[](string s){for(char &c:s)c=tolower((unsigned char)c);return s;};
    string needle=lower(query);
    for(auto &item:unfiltered)
        if((!hidden||item.name.front()!='.') && (needle.empty()||lower(item.name).find(needle)!=string::npos))
            items.push_back(item);
    stable_sort(items.begin(),items.end(),[&](const Item &a,const Item &b){
        if(a.dir!=b.dir)return a.dir;
        auto x=strtoull(a.bytes.c_str(),nullptr,10), y=strtoull(b.bytes.c_str(),nullptr,10);
        if(sortMode==1 && x!=y)return x>y;
        if(sortMode==2 && a.modified!=b.modified)return a.modified>b.modified;
        return lower(a.name)<lower(b.name);
    });
}
string itemMeta(const Item &item) {
    return item.dir?L("Klasör","Folder"):quantity(strtoull(item.bytes.c_str(),nullptr,10));
}
string dateText(const Item &item){
    time_t when=item.modified;
    tm stamp{}; char buffer[32]{};
    if(when>0 && gmtime_r(&when,&stamp))strftime(buffer,sizeof buffer,"%d.%m.%Y   %H:%M",&stamp);
    return buffer;
}
void glyph(Rect r,const Item &item){
    const string ext=fileType(item);
    int w=min(r.w*8/10,r.h*9/10), x=r.x+(r.w-w)/2,y=r.y+(r.h-w)/2;
    if(item.dir){
        Color gold=light?0xd68922:0xf0b557;
        p.rounded({x,y+w/7,w/2,w/3},w/12,gold);
        p.rounded({x,y+w/4,w,w*2/3},w/10,gold);
        p.rounded({x,y+3*w/8,w,w*13/24},w/10,mix(gold,0xffffff,48));
        return;
    }
    Color tint=ext=="IMG"?0xa599ef:ext=="ZIP"?0xd89648:ext=="UKEENC"?0x61b6a9:
               ext=="PNG"||ext=="JPG"?0xd57495:0x619bda;
    p.rounded({x+w/9,y,w*7/9,w},w/10,mix(tint,0xffffff,165));
    p.rounded({x,y+w*2/5,w,w/2},w/14,tint);
    if(w>=u(38))label({x,y+w*2/5,w,w/2},ext=="UKEENC"?"ENC":ext.substr(0,4),14,0x161820,1);
    else p.box(x+w/4,y+w*3/5,w/2,max(1,w/14),0xffffff);
}
void previewDraw(Rect area){
    if(previewData.starts_with("RGB\t")){
        auto pos=previewData.find('\n');
        int w=0,h=0;
        if(pos==string::npos||sscanf(previewData.c_str(),"RGB\t%d\t%d",&w,&h)!=2||
           w<=0||h<=0||w>192||h>192||previewData.size()-pos-1<size_t(w*h*6))return;
        auto digit=[](char c){return c<='9'?c-'0':tolower((unsigned char)c)-'a'+10;};
        double f=min(double(area.w)/w,double(area.h)/h);
        int l=area.x+(area.w-int(w*f))/2,t=area.y+(area.h-int(h*f))/2;
        for(int y=0;y<h;y++)for(int x=0;x<w;x++){
            Color rgb=0;
            for(int k=0;k<6;k++)rgb=rgb*16+digit(previewData[pos+1+(y*w+x)*6+k]);
            p.box(l+int(x*f),t+int(y*f),int((x+1)*f)-int(x*f),int((y+1)*f)-int(y*f),rgb);
        }
        return;
    }
    if(previewData.empty()){
        glyph(area.cell(0,0,1,2),chosen);
        label(area.cell(0,1,1,2),itemMeta(chosen),18,muted,1);return;
    }
    istringstream stream(previewData);
    int n=0,lineHeight=u(26);
    for(string s;getline(stream,s);){
        if(n++<previewLine)continue;
        if(area.h<lineHeight)break;
        label({area.x,area.y,area.w,lineHeight},s,17,fg);
        area.y+=lineHeight;area.h-=lineHeight;
    }
}
void browserDraw(){
    int gap=u(8);
    Rect a{left,bar+gap,W-2*left,bottom-bar-2*gap};
    pageArea=a;
    int h=min({u(52),a.h/9,(H-bottom)*4/5});
    auto nav=[&](int i){return Rect{a.x,a.y,a.w,h}.cell(readingColumn(i,5),0,5,1,gap);};
    chip(nav(0),FileHome,L("Ev","Home"),folder.starts_with("home"));
    chip(nav(1),FileUsb,imageMount?L("İmaj","Image"):"USB",folder.starts_with("usb"));
    if(!fileQueue)chip(nav(2),FileNew,L("+ Klasör","+ Folder"));
    else chip(nav(2),QueueOpen,to_string(finished)+"/"+to_string(taskCount),true);
    if(!fileQueue)chip(nav(3),FindFile,query.empty()?L("Ara","Search"):L("Temizle","Clear"),!query.empty());
    Rect more=nav(4);
    chip(more,FileOptions,"",overlay==Overlay::Options);
    int dx=min(more.w/4,h*2/3);
    for(int i=-1;i<=1;i++)p.box(more.x+dx/3,more.y+h/2+i*dx/4,dx*2/3,max(2,u(2)),fg);
    label({more.x+dx,more.y,more.w-dx,h},L("Ayarlar","Settings"),17,fg,1);
    Rect path{a.x,a.y+h+gap,a.w,h};
    chip({path.x,path.y,h,h},FileParent,"↑");
    int actionWidth=path.w/6;
    if(!fileQueue&&netFd<0){
        chip({path.x+path.w-actionWidth*2,path.y,actionWidth-gap,h},SelectFiles,
            selecting?to_string(marked.size())+" ×":L("Seç","Select"),selecting);
        chip({path.x+path.w-actionWidth,path.y,actionWidth,h},selecting?MarkAll:Analyze,
            selecting?L("Tümü","All"):L("Analiz","Analyze"));
        path.w-=actionWidth*2+gap;
    }
    path.x+=h+gap;path.w-=h+gap;
    panel(path,cell);
    auto parent=folder.rfind('/');
    label(path.pad(u(15),0),(imageMount&&folder.starts_with("usb")?L("İmaj · Salt okunur","Image · Read only")+folder.substr(3):folder)+
        (query.empty()?"":"    ·    "+query),19,fg);
    if(!fileQueue)hit(path,AddressBar);
    Rect body{a.x,path.y+h+gap,a.w,a.h-2*h-2*gap};
    panel(body,cell);
    int rows=clamp(body.h/u(56),3,12),cols=1;
    Rect listing=body.pad(u(9),u(5));
    if(viewMode==3){
        Rect active=listing.cell(onRight?1:0,0,2,1,gap);
        dropZone=listing.cell(onRight?0:1,0,2,1,gap);
        panel(dropZone,dragging?mix(cell,blue,70):alt);
        hit(dropZone,OtherPane);
        label({dropZone.x+gap,dropZone.y,dropZone.w-gap,h},dragging?
            L("Buraya kopyala","Copy here"):otherPath,17,dragging?fg:muted);
        label({active.x+gap,active.y,active.w-gap,h},folder,17,blue);
        listing={active.x,active.y+h,active.w,active.h-h};
        rows=clamp(listing.h/u(56),2,12);
        Rect other={dropZone.x,dropZone.y+h,dropZone.w,dropZone.h-h};
        int j=0;
        for(const auto &it:otherItems){
            if(hidden&&it.name.front()=='.')continue;
            if(j++<otherOffset)continue;
            auto row=other.cell(0,j-otherOffset-1,1,rows);
            int side=min(row.h,u(44));
            glyph({row.x,row.y,side,row.h},it);
            label({row.x+side,row.y,row.w-side-gap,row.h},it.name,17,muted);
            if(j-otherOffset>=rows)break;
        }
    }else if(viewMode==1){
        cols=vertical?3:4;rows=vertical?4:3;
    }else if(viewMode==2){
        auto col=[&](int i){return listing.cell(i,0,3,1,gap);};
        Rect first=col(0),right=col(2);
        p.box(first.x+first.w+gap/2,first.y,u(1),first.h,rule);
        p.box(right.x-gap/2,right.y,u(1),right.h,rule);
        if(parent==string::npos){
            chip(first.cell(0,0,1,rows,gap),FileHome,L("Ev klasörü","Home folder"),folder=="home");
            chip(first.cell(0,1,1,rows,gap),FileUsb,imageMount?L("İmaj","Image"):"USB",folder=="usb");
        }else{
            chip(first.cell(0,0,1,rows,gap),FileParent,"↑  "+folder.substr(0,parent));
            for(int i=0;i<min(rows-1,int(peers.size()));i++)
                chip(first.cell(0,i+1,1,rows,gap),FirstPeer+i,peers[i],folder.substr(parent+1)==peers[i]);
        }
        if(chosen.name.empty()){
            label(right,L("Önizleme için seç","Select to preview"),17,muted,1);
        }else{
            auto header=right.cell(0,0,1,rows);
            label(header,chosen.name,18,fg,1);
            previewDraw({right.x+gap,right.y+header.h,right.w-2*gap,right.h-2*header.h});
            if(!fileQueue)chip(right.cell(0,rows-1,1,rows,gap),MoreActions,L("İşlemler","Actions"));
        }
        listing=col(1);
    }
    capacity=cols*rows;
    rowPixels=max(1,listing.h/rows);fileCols=cols;
    for(int i=scrollShift>0?-cols:0;i<capacity+(scrollShift<0?cols:0)&&fileOffset+i<int(items.size());i++){
        if(fileOffset+i<0)continue;
        auto &it=items[fileOffset+i];
        auto r=listing.cell((i+cols)%cols,0,cols,rows);
        r.y+=((i+cols)/cols-1)*rowPixels+scrollShift;
        int end=min(listing.y+listing.h,r.y+rowPixels);
        r.y=max(r.y,listing.y);r.h=end-r.y;
        if(r.h<u(24))continue;
        bool interactive=!scrollShift&&!scrolling;
        bool selected=(selecting?marked.count(it.name)!=0:it.name==chosen.name)||heldId==EntryFirst+i;
        if(selected)panel(r,mix(cell,blue,45));
        if(viewMode==1){
            int line=min(r.h/4,u(28));
            glyph({r.x,r.y,r.w,r.h-line*2},it);
            label({r.x,r.y+r.h-line*2,r.w,line},it.name,18,fg,1);
            label({r.x,r.y+r.h-line,r.w,line},itemMeta(it),15,muted,1);
            if(interactive)hit(r,EntryFirst+i);
        }else{
            int side=min(r.h,u(48)),right=r.x+r.w;
            glyph({r.x,r.y,side,r.h},it);
            Rect name{r.x+side+gap,r.y,r.w-side*2-gap,r.h};
            if(viewMode==0){
                name.w=r.w*46/100-side-gap;
                label({r.x+r.w*47/100,r.y,r.w*18/100,r.h},itemMeta(it),16,muted);
                label({r.x+r.w*66/100,r.y,r.w*34/100-side,r.h},dateText(it),16,muted);
            }
            label(name,it.name,18,fg);
            Rect dots{right-side,r.y,side,r.h};
            if(!fileQueue){
                label(dots,selecting?(selected?"✓":"□"):it.dir&&viewMode==2?"›":"•••",17,muted,1);
                if(interactive&&!selecting)hit(dots,FirstMenu+i);
            }
            if(interactive)hit({r.x,r.y,r.w-(selecting||fileQueue?0:side),r.h},EntryFirst+i);
            if(i+1<rows)p.box(r.x+side,r.y+r.h-1,r.w-side,1,rule);
        }
    }
    if(items.empty())label(listing,query.empty()?L("Klasör boş","Empty folder"):L("Eşleşme yok","No matches"),18,muted,1);
    Rect footbar{left,bottom+(H-bottom-h)/2,W-2*left,h};
    Rect home=footbar.cell(readingColumn(6,7),0,7,1,gap);
    chip(home,ToHome,L("Ana ekran","Home"));
    footbar.w-=home.w+gap;
    if(rightToLeft())footbar.x+=home.w+gap;
    auto fb=[&](int i){return footbar.cell(i,0,6,1,gap);};
    if(fileOffset)chip(fb(0),FilePrev,"‹");
    label({fb(1).x,fb(1).y,fb(2).x+fb(2).w-fb(1).x,h},items.empty()?"0":
        to_string(fileOffset+1)+"–"+to_string(min(int(items.size()),fileOffset+capacity))+" / "+to_string(items.size()),17,muted,1);
    if(fileOffset+capacity<int(items.size()))chip(fb(3),FileNext,"›");
    if(fileQueue){
        chip(fb(4),QueueOpen,L("Kuyruk","Queue"),true);
        chip(fb(5),QueuePause,paused?L("Sürdür","Resume"):L("Duraklat","Pause"));
        return;
    }
    if(selecting){
        if(!marked.empty())chip(fb(4),CopyMarked,L("Kopyala","Copy"),true);
        chip(fb(5),SelectFiles,L("Vazgeç","Cancel"));
        return;
    }
    if(!clip.empty()||!batch.empty())chip(fb(4),FilePaste,L("Yapıştır","Paste"),true);
    else chip(fb(4),VaultArchives,L("Arşivler","Archives"));
    if(folder.starts_with("usb") && netFd<0)chip(fb(5),UnmountDrive,L("Ayır","Unmount"));
    else chip(fb(5),ToolFirst+2,L("Yedekle","Backup"));
}
void menuDraw(){
    if(overlay==Overlay::None||page!=Manager)return;
    buttons.clear();
    bool menu=overlay==Overlay::Context||overlay==Overlay::More||overlay==Overlay::Analysis||overlay==Overlay::Options;
    bool image=overlay==Overlay::Image;
    vector<pair<int,string>> options;
    if(overlay==Overlay::Options){
        options={{ViewList,L("Liste","List")},{ViewGrid,L("Izgara","Grid")},
                 {ViewColumns,L("Sütun","Columns")},{DualPane,L("Çift","Dual")},
                 {OrderFiles,sortMode==0?L("Ad ↑","Name ↑"):sortMode==1?L("Boyut ↓","Size ↓"):L("Tarih ↓","Date ↓")},
                 {ToggleDot,L("Gizli dosyalar","Hidden files")},{ReloadFiles,L("Yenile","Refresh")}};
    }else if(overlay==Overlay::Analysis){
        options={{DiskUsage,L("Alan kullanımı","Storage usage")},{Duplicates,L("Yinelenen dosyalar","Duplicate files")}};
    }else if(overlay==Overlay::Context){
        options={{FileEnter,chosen.dir?L("Aç","Open"):L("Önizle","Preview")},
        {DetailFirst,L("Kopyala","Copy")},{DetailFirst+1,L("Kes","Cut")},
        {DetailFirst+2,L("Yeniden adlandır","Rename")},
        {Properties,L("Özellikler","Properties")},
        {SwitchMenu,L("Diğer işlemler  ›","More actions  ›")},{DetailFirst+5,L("Sil","Delete")}};
    }else if(overlay==Overlay::More){
        auto ext=fileType(chosen);
        if(ext=="IMG")options.emplace_back(MountImage,L("Salt okunur bağla","Mount read-only"));
        if(ext=="IMG")options.emplace_back(WriteImage,L("Bölüme yaz…","Write to partition…"));
        if(ext=="ZIP"){
            options.emplace_back(InspectZip,L("İçeriği göster","View contents"));
            options.emplace_back(ExtractFile,L("Klasöre çıkar","Extract to folder"));
            options.emplace_back(InstallFile,L("Kurulumu denetle…","Verify installer…"));
        }else options.emplace_back(CompressFile,L("ZIP oluştur","Create ZIP"));
        if(!chosen.dir)options.emplace_back(ext=="UKEENC"?DecryptFile:EncryptFile,
            ext=="UKEENC"?L("Şifreyi çöz","Decrypt"):L("Şifrele","Encrypt"));
        options.emplace_back(DetailFirst+3,L("İzinler","Permissions"));
        options.emplace_back(DetailFirst+4,L("Sahiplik","Ownership"));
        options.emplace_back(SwitchMenu,L("‹  Geri","‹  Back"));
    }
    int gap=u(9),line=min(u(49),H/12),w=menu?min(W*7/10,u(348)):min(W*86/100,u(770));
    int h=menu?line*int(options.size()+1)+gap*2:image?min(H*72/100,u(412)):H*68/100;
    int x=menu?clamp(anchorX-u(32),gap,W-w-gap):(W-w)/2;
    int y=menu?clamp(anchorY-line/2,gap,H-h-gap):(H-h)/2;
    floating={x,y,w,h};
    // Keep the folder visible beneath the menu. Its buttons stay disabled.
    p.rounded({x+u(3),y+u(6),w,h},u(17),mix(bg,0,40));
    panel(floating,rule);
    panel(floating.pad(u(1),u(1)),light?cell:0x303237);
    auto inside=floating.pad(gap,gap);
    Rect title{inside.x,inside.y,inside.w-line,line};
    label(title.pad(gap,0),overlay==Overlay::Options?L("Dosya ayarları","File settings"):
        overlay==Overlay::Analysis||(overlay==Overlay::Report&&(operation==25||operation==26))?folder:chosen.name,19,fg);
    chip({title.x+title.w,title.y,line,line-gap},CloseMenu,"×");
    p.box(inside.x,inside.y+line-1,inside.w,1,rule);
    if(menu){
        int i=0;
        for(auto &[id,text]:options){
            Rect row{inside.x,inside.y+line*++i,inside.w,line};
            if(overlay==Overlay::Options && (id==(viewMode==3?DualPane:ViewList+viewMode)||(id==ToggleDot&&!hidden)))
                panel(row,mix(cell,blue,78));
            label(row.pad(u(14),0),text,18,id==DetailFirst+5?red:fg);
            hit(row,id);
        }
        return;
    }
    Rect body{inside.x+gap,inside.y+line+gap,inside.w-2*gap,inside.h-line*2-gap*2};
    auto tail=[&](int i){return Rect{inside.x,inside.y+inside.h-line,inside.w,line}.cell(i,0,3,1,gap);};
    if(overlay==Overlay::Report||overlay==Overlay::Preview){
        int bh=min(u(39),body.h/5);
        label({body.x,body.y,body.w,bh},overlay==Overlay::Report?editTitle():itemMeta(chosen)+"   ·   "+chosen.mode+"   ·   "+dateText(chosen),16,muted);
        previewDraw({body.x,body.y+bh,body.w,body.h-bh});
        if(previewLine)chip(tail(0),PreviewUp,"↑");
        if(!previewData.starts_with("RGB\t") && count(previewData.begin(),previewData.end(),'\n')>previewLine+1)
            chip(tail(1),PreviewDown,"↓");
        if(overlay==Overlay::Report&&operation==29&&!chosen.dir)chip(tail(2),Checksum,"SHA-256",true);
        else if(overlay==Overlay::Preview&&!fileQueue)chip(tail(2),MoreActions,L("İşlemler","Actions"),true);
    }else if(image){
        label(body.cell(0,0,1,4),reviewRange,19,fg,1);
        label(body.cell(0,1,1,4),itemMeta(chosen),18,muted,1);
        paragraphs({body.x,body.y+body.h/2,body.w,body.h/2},
            L("Hedef bölümdeki veriler kaybolabilir. Yedeğini ve bölüm numarasını kontrol et. Yazma işlemi kesilemez.",
            "Data on the selected partition may be lost. Check your backup and partition number. Writing cannot be cancelled."),18,red);
        chip(tail(0),CloseMenu,L("Vazgeç","Cancel"));
        chip(tail(2),ConfirmImage,L("Yaz…","Write…"));
    }else{
        label(body.cell(0,0,1,6),L("USB veri bölümünü seç","Select USB data partition"),19,muted);
        for(int i=0;i<5&&i+targetOffset<int(targets.size());i++)
            chip(body.cell(0,i+1,1,6,gap),FirstTarget+i,targets[targetOffset+i]);
        if(targetOffset)chip(tail(0),PreviewUp,"↑");
        if(targetOffset+5<int(targets.size()))chip(tail(1),PreviewDown,"↓");
        chip(tail(2),CloseMenu,L("Vazgeç","Cancel"));
    }
}
bool fileMedia(int op,string &out){
    array<char,32768> buf{};
    int rc=b && local_media?local_media(b,op,pathName().c_str(),targetRow,buf.data(),buf.size()):13;
    out=buf.data();
    if(rc){
        string msg=L("İşlem durdu. ","Operation stopped. ")+out;
        if(op==4&&operation==23)msg=L("Yazma doğrulanamadı. Diski kontrol et. ","Write not verified. Check disk. ")+out;
        notice(msg,Manager);
    }
    return !rc;
}
void launchFile(int op,const string &target){
    if(!fileOp(op,pathName(),target))return;
    operation=op;
    phase="work";jobPath=pathName();doneBytes=allBytes=0;cancelling=false;
    go(Transfer);
}
void showFile(){
    if(chosen.dir){
        loadDir(pathName());return;
    }
    clearPreview();
    if(!fileOp(16,pathName(),"",&previewData))return;
    if(previewData.starts_with("E_IMG_CODEC")||previewData=="SVG · E_IMG_CODEC")
        previewData=L("Bu biçim desteklenmiyor. PNG, JPEG veya WebP seçin.","Unsupported image. Choose PNG, JPEG or WebP.");
    else if(previewData.find(" · E_IMG_SIZE")!=string::npos)
        previewData=L("Görsel 24 MiB sınırını aşıyor.","Image exceeds 24 MiB.");
    else if(previewData.ends_with(" · E_IMG_DECODE"))
        previewData=previewData.substr(0,previewData.find(" ·"))+L(" · Görsel çözülemedi. Boyutu ve biçimi kontrol edin."," · Cannot decode. Check dimensions and format.");
    overlay=viewMode==2?Overlay::None:Overlay::Preview;
    dirty=true;
}
void contextAt(int index,int x,int y){
    if(selecting||fileQueue||index<0||index>=int(items.size())||page!=Manager)return;
    clearPreview();
    chosen=items[index];operation=0;
    overlay=Overlay::Context;
    anchorX=x;anchorY=y;focus=false;selection=0;dirty=true;
}
int rowPixels=1,fileCols=1,scrollShift=0,scrollOrigin=0,settleFrom=0;
bool scrolling=false;
Clock::time_point scrollFrame{},settleStart{};
void resetScroll(){
    scrollFrame={};scrollShift=0;scrolling=false;heldId=-1;heldUntil={};dragging=false;
}
void scrollTick(Clock::time_point now){
    if(scrollFrame==Clock::time_point{}||now<scrollFrame)return;
    double k=clamp(1.-duration_cast<milliseconds>(now-settleStart).count()/140.,0.,1.);
    scrollShift=int(settleFrom*k*k);
    if(scrollShift)scrollFrame=now+milliseconds(1000/max(60,int(p.mode.vrefresh)));
    else scrollFrame={};
    dirty=true;
}
void scrollTo(int y,bool end){
    int limit=max(0,(int(items.size())-capacity+fileCols-1)/fileCols);
    int pixels=clamp(scrollOrigin*rowPixels+holdY-y,0,limit*rowPixels);
    int row=(pixels+rowPixels/2)/rowPixels;
    fileOffset=row*fileCols;scrollShift=row*rowPixels-pixels;
    scrolling=!end;dirty=true;
    if(end&&scrollShift){
        settleFrom=scrollShift;
        settleStart=scrollFrame=Clock::now();
    }
}
void fileHeld(Clock::time_point now){
    if(heldId<0||dragging||now<heldUntil)return;
    if(page==Manager&&!jobLocked&&!backlightOff&&!statusOpen)
        contextAt(heldId-EntryFirst+fileOffset,holdX,holdY);
    heldId=-1;heldUntil={};
}
void fileMotion(int x,int y){
    if(scrolling){scrollTo(y,false);return;}
    if(heldId<0)return;
    if(!dragging&&abs(y-holdY)>u(4)&&abs(y-holdY)>abs(x-holdX)){
        heldUntil={};heldId=-1;scrollOrigin=fileOffset/fileCols;
        scrollTo(y,false);return;
    }
    if(viewMode==3&&!fileQueue&&netFd<0&&(dragging||abs(x-holdX)>u(18))){
        dragging=true;heldUntil={};dirty=true;return;
    }
    if(abs(y-holdY)>u(18)||abs(x-holdX)>u(18)){
        heldUntil={};heldId=-1;
        dirty=true;
    }
}
void releaseDrag(int x,int y){
    int i=heldId-EntryFirst+fileOffset;
    dragging=false;heldUntil={};heldId=-1;dirty=true;
    if(i<0||i>=int(items.size())||page!=Manager||viewMode!=3||fileQueue||
       overlay!=Overlay::None||statusOpen||x<dropZone.x||x>=dropZone.x+dropZone.w||
       y<dropZone.y||y>=dropZone.y+dropZone.h)return;
    if(!selecting||!marked.count(items[i].name))marked={items[i].name};
    collectBatch();
    confirmBatch(otherPath);
}
bool browserPress(int id){
    if(fileQueue){
        if(id==QueueOpen){go(Transfer);return true;}
        if(id==QueueBackground){go(Manager);return true;}
        if(id==QueuePause){
            if(!cancelling && fileOp(paused?24:23,""))paused=!paused;
            return true;
        }
    }
    if(page!=Manager)return false;
    if(id==FileOptions){
        anchorX=rightToLeft()?left:W-left;anchorY=bar;
        overlay=Overlay::Options;selection=0;return true;
    }
    if(overlay==Overlay::Options)closeMenu();
    if(id>=FirstMenu&&id<FirstMenu+16){
        contextAt(id-FirstMenu+fileOffset,tapX<0?W/2:tapX,holdY);return true;
    }
    if(id>=FirstPeer&&id<FirstPeer+int(peers.size())){
        loadDir(folder.substr(0,folder.rfind('/')+1)+peers[id-FirstPeer]);return true;
    }
    if(id>=FirstTarget&&id<FirstTarget+5 && overlay==Overlay::Targets){
        if(!touchPress)return true;
        targetRow=id-FirstTarget+targetOffset;
        if(fileMedia(2,reviewRange)){
            overlay=Overlay::Image;
            writeAfter=Clock::now()+seconds(2);
        }
        return true;
    }
    if(id>=ViewList&&id<=ViewColumns){
        viewMode=id-ViewList;fileOffset=0;otherPath.clear();otherItems.clear();onRight=false;otherOffset=0;return true;
    }
    if(id>=DetailFirst&&id<DetailFirst+6)closeMenu();
    switch(id){
    case DualPane:
        if(viewMode!=3){
            query.clear();arrange();
            otherItems=unfiltered;otherPath=folder;otherOffset=0;onRight=false;
            viewMode=3;
        }
        break;
    case OtherPane:
        if(viewMode==3)activatePane();
        break;
    case AddressBar:operation=28;go(EditName);append(folder);break;
    case SelectFiles:marked.clear();selecting=!selecting;chosen={};clearPreview();break;
    case MarkAll:
        if(marked.size()==items.size())marked.clear();
        else for(auto &it:items)if(marked.size()<128)marked.insert(it.name);
        break;
    case CopyMarked:collectBatch();break;
    case Analyze:anchorX=W*3/4;anchorY=H/4;overlay=Overlay::Analysis;break;
    case DiskUsage:case Duplicates:
        operation=id==DiskUsage?25:26;
        if(fileOp(operation,folder)){
            doneBytes=allBytes=0;cancelling=false;jobPath=folder;
            phase="scan";go(Transfer);
        }
        break;
    case Properties:
        operation=29;clearPreview();
        previewData=fileType(chosen)+"   ·   "+chosen.bytes+" B\n"+
            dateText(chosen)+" UTC\n"+L("İzinler","Mode")+"  "+chosen.mode+"\nUID  "+chosen.uid+"   ·   GID  "+chosen.gid+"\n"+folder;
        overlay=Overlay::Report;break;
    case Checksum:launchFile(27,"");break;
    case CloseMenu:closeMenu();break;
    case SwitchMenu:overlay=overlay==Overlay::Context?Overlay::More:Overlay::Context;selection=0;break;
    case MoreActions:anchorX=W*2/3;anchorY=H/3;overlay=Overlay::Context;break;
    case FileEnter:closeMenu();showFile();break;
    case ReloadFiles:loadDir(folder);break;
    case OrderFiles:sortMode=(sortMode+1)%3;arrange();break;
    case ToggleDot:hidden=!hidden;marked.clear();arrange();break;
    case FindFile:
        if(!query.empty()){query.clear();arrange();}
        else{operation=16;go(EditName);}
        break;
    case PreviewUp:case PreviewDown:{
        int d=id==PreviewUp?-1:1;
        if(overlay==Overlay::Targets)targetOffset=clamp(targetOffset+d*5,0,max(0,int(targets.size())-1));
        else previewLine=clamp(previewLine+d*max(1,(floating.h-2*u(56)-u(70))/u(26)),0,max(0,int(count(previewData.begin(),previewData.end(),'\n'))-1));
        break;}
    case EncryptFile:case DecryptFile:
        operation=id==EncryptFile?17:18;go(EditName);break;
    case CompressFile:case ExtractFile:
        operation=id==CompressFile?21:20;go(EditName);
        append(chosen.name+(operation==21?".zip":".files"));break;
    case InspectZip:launchFile(19,"");break;
    case MountImage:{
        string text;
        if(touchPress&&fileMedia(8,text)){resetPanes();imageMount=true;loadDir("usb");}
        break;}
    case UnmountDrive:{
        string text;
        if(touchPress && fileMedia(6,text)){resetPanes();clip.clear();imageMount=false;loadDir("home");}
        break;}
    case InstallFile:{
        string text;
        if(touchPress && fileMedia(5,text)){
            operation=24;jobPath=chosen.name;phase="copy";doneBytes=allBytes=0;go(Transfer);
        }break;}
    case WriteImage:{
        string text;
        if(touchPress && fileMedia(1,text)){
            targets.clear();targetOffset=0;
            istringstream data(text);
            for(string s;getline(data,s);)targets.push_back(s);
            overlay=Overlay::Targets;
        }break;}
    case ConfirmImage:
        if(touchPress && overlay==Overlay::Image){auto range=reviewRange;operation=23;go(EditName);reviewRange=range;}
        break;
    default:return false;
    }
    return true;
}
