// SPDX-License-Identifier: MIT
// The command surface shares the same network, file and governor implementations
// as the panel. There is no command interpreter in the privileged process.
string lastServiceResult="idle";
// Only validated requests are ever displayed. Leaving the page cancels consent.
static constexpr int ToolReview=1197;
string reviewCommand, reviewText;
int colorTest=-1;
Clock::time_point reviewAfter{};
bool toolBusy() const {
    return jobRunning()||checkingFirmware()||zipBusy||netBusy||serviceFiles;
}
string toolReply(const string &line,bool approved=false){
    auto result=usbQuery(approved?18:17,line);
    if(result=="!")return "error: tool unavailable";
    if(!approved && result.starts_with("@confirm ")){
        if(toolBusy()||page==Auth||page==Confirm||page==Planner||page==Terminal||jobLocked)
            return "error: busy";
        go(Confirm);
        reviewCommand=line;
        reviewText=result.substr(9);
        reviewAfter=Clock::now()+seconds(2);
        request=ToolReview;
        lastServiceResult="waiting for local confirmation";
        return "approve on tablet within 45s; use ukerec result";
    }
    if(result=="LOCAL_LUKS_UNLOCK" && line=="luks\tunlock"){
        if(toolBusy())return "error: busy";
        press(Decrypt);
        return "enter passphrase on tablet";
    }
    if(result.starts_with("@worker ") && (line.starts_with("repair\t")||line.starts_with("journal\t")||
       line.starts_with("systemctl\t")||line.starts_with("dnf\t")||
       line.starts_with("rpm\t")||line.starts_with("disk\t"))){
        if(toolBusy()||netFd<0||guest())return "error: Fedora service not ready";
        for(int i=80;i<=108;i++)if(result=="@worker "+to_string(i) && (i<92||(i>=96&&i<=107)||approved)){
            netSend(i);
            if(netBusy!=i)return "error: unavailable";
            shellOperation=i;
            lastServiceResult="running";
            return "queued; use ukerec wait network";
        }
        return "error: invalid operation";
    }
    return result;
}
int shellOperation=0, pendingRotation=-1;
bool serviceFiles=false, offlineFiles=false;
shared_future<string> firmwareCheck;
bool checkingFirmware() const {
    return firmwareCheck.valid() && firmwareCheck.wait_for(chrono::seconds(0))!=future_status::ready;
}
string fileResult="idle";
void pollCopy(){
    if(!serviceFiles || !b)return;
    char reply[32769]={};
    int rc=files(b,9,"","",reply,sizeof(reply));
    fileResult=rc?"error: file errno "+to_string(rc):string(reply);
    if(rc || fileResult.starts_with("done")){
        serviceFiles=false;
        dirty=true;
    }
}
bool backgroundSafe() const {
    return netBusy==5 || netBusy==10 || netBusy==13 || netBusy==14 ||
           (netBusy>=40 && netBusy<=46) || netBusy==50 || (netBusy>=53 && netBusy<=59 && netBusy!=56 && netBusy!=58) || (netBusy>=65 && netBusy<=91) || (netBusy>=96 && netBusy<=107);
}
string taskName() const {
    switch(netBusy){
    case -1:return "startup";
    case 0:return "idle";
    case 1:case 2:return "scan";
    case 3:case 66:return "connect";
    case 4:case 5:return "images";
    case 6:case 7:case 8:case 17:case 18:case 19:return "ssh";
    case 9:case 10:case 13:case 14:return "check";
    case 11:case 12:return "dnf";
    case 72:return "firmware";
    case 70:case 71:return "network";
    default:return ((netBusy>=92&&netBusy<=95)||netBusy==108)?"repair":netBusy>=80?"inspection":netBusy>=65?"profiles":netBusy>=40?"backup":"installation";
    }
}
string serviceStatus(){
    return "SERVICE       PRIORITY  STATE\n"
        "safety        critical  running\n"
        "display       high      "+to_string(p.rot*90)+" degrees\n"
        "serial        high      "+(serialLive?string("running"):string("off"))+
        "\nadb           normal    "+(adbStarting?"starting":adbLive?"running":page==Sharing&&request==96?"sideload":"off")+
        "\nterminal      normal    "+(ramLive?"running":"off")+
        "\nwifi          normal    "+(netFd<0||offlineFiles?"off":netBusy==-1?"starting":"running")+
        "\nssh           normal    "+(remoteInfo.empty()?"off":remoteInfo[0]=="1"?"password + keys":"keys")+
        "\nfiles         normal    "+((serviceFiles||page==Transfer)?"transferring":netFd<0?"off":netBusy==-1?"starting":b&&status(b,23)?"ready":guest()?"guest":"unavailable")+
        "\nmaintenance   low       "+taskName();
}
string dispatchService(const vector<string>& v){
    if(v.empty()||!b||page==LockedScreen||jobLocked)return "error: locked";
    auto at=[&](size_t n){return n<v.size()?v[n]:string();};
    const auto &group=v[0];
    const auto sub=at(1);
    if(page==Confirm && request==ToolReview && group!="result" && group!="status" && group!="jobs")
        return "error: pending local confirmation";
    if(group=="status" && v.size()==2 && sub=="--json"){
        return string("{\"serial\":")+(serialLive?"true":"false")+
            ",\"adb\":"+(adbLive || (page==Sharing&&request==96)?"true":"false")+
            ",\"wifi\":"+(netFd>=0&&!offlineFiles?"true":"false")+
            ",\"terminal\":"+(ramLive?"true":"false")+
            ",\"fedora_user\":"+(netFd>=0&&!guest()&&b&&status(b,23)?"true":"false")+
            ",\"files_busy\":"+((serviceFiles||fileQueue||page==Transfer)?"true":"false")+
            ",\"view\":\""+(page==Home?"home":page==Settings?"settings":page==Manager?"files":page==Network?"network":page==Usb?"usb":page==Terminal?"terminal":"other")+"\""+
            ",\"firmware_busy\":"+(checkingFirmware()?"true":"false")+
            ",\"battery\":"+to_string(health.capacity)+",\"slot\":"+to_string(slot)+
            ",\"task\":\""+taskName()+"\"}";
    }
    if(group=="job" && v.size()==2){
        if(sub=="network")return netBusy?"running":lastServiceResult;
        if(sub=="firmware")return dispatchService({"firmware","status"});
        if(sub=="files"){pollCopy();return serviceFiles?"running":fileResult;}
        if(sub=="tools")return toolReply("job\ttools");
        return "error: files|network|firmware|tools";
    }
    if(group=="cancel"&&v.size()==2){
        if(sub=="files")return dispatchService({"files","cancel"});
        return "error: only the active file job supports cancellation";
    }
    if(group=="display" && sub=="refresh-rate" && v.size()==2)
        return p.fd>=0 && p.mode.vrefresh ? "Recovery DRM mode "+to_string(p.mode.hdisplay)+"x"+
            to_string(p.mode.vdisplay)+" @ "+to_string(p.mode.vrefresh)+" Hz" : "DRM mode unavailable";
    if(group=="inspect" || group=="gpu" || group=="ram" || group=="ufs" || group=="battery" ||
       group=="charging" || group=="audio" || group=="bluetooth" || group=="dsp" ||
       group=="touch" || group=="regulators" || group=="clocks" || (group=="network" && sub!="reset") ||
       (group=="thermal" && sub=="zones") || (group=="display" && sub=="panel") ||
       (group=="cpu" && (sub=="cores" || sub=="frequencies" || sub=="governor")) ||
       (group=="wifi" && (sub=="firmware" || sub=="signal" || sub=="diagnostics")) ||
       group=="boot" || group=="doctor" || group=="partition" || group=="disk" ||
       group=="test" || group=="capabilities" || group=="report" || group=="luks" ||
       group=="journal" || group=="systemctl" || group=="dnf" ||
       group=="repair" || group=="rpm" || group=="dmesg" ||
       group=="pstore" || group=="kernel" || group=="modules" || group=="drivers" ||
       group=="dt" || (group=="firmware" && sub=="missing")){
        if(page==Auth||page==Confirm||page==Planner||page==NetConfirm ||
           (page==Terminal && (!ramLive || group=="test" || group=="partition" || group=="luks" || group=="repair" || group=="boot")))
            return "error: finish current dialog first";
        if((group=="partition"||group=="repair"||group=="boot"||group=="test"||group=="luks")&&toolBusy())
            return "error: busy";
        string frame;
        for(auto &x:v){if(x.empty())return "error: invalid arguments";if(!frame.empty())frame+='\t';frame+=x;}
        if(frame=="partition\tinternal"){
            if(!serialLive||guest())return "error: local serial login required";
            if(netFd>=0 && !exclusiveVolume())return "error: volume busy";
            if(!authenticated())return "error: authenticate on the tablet first";
            begin(FileAuth,Planner);
            return "review the data partition layout on the tablet; no remote apply";
        }
        if(frame=="test\tdisplay"){
            go(Home);
            colorTest=0;
            return "tap screen for red, green, blue, white, black and exit";
        }
        return toolReply(frame);
    }
    if(group=="usb"&&sub=="speed"&&v.size()==2){
        auto fields=usbLines(0);
        if(fields.size()<4)return "error: UDC unavailable";
        return "state="+fields[1]+" current="+fields[2]+" maximum="+fields[3];
    }
    if(group=="jobs")return serviceStatus()+"\nWait IDs: files, network, firmware, tools\ntools: "+(usbQuery(17,"job\ttools")=="running"?"running":"idle");
    if(group=="ps"||group=="status")return serviceStatus();
    if(group=="firmware" && sub!="stage"){
        if(v.size()!=2)return "error: firmware list|verify|audit|status";
        if(sub=="list")return grafit::oem::catalog();
        if(sub=="status")return !firmwareCheck.valid()?"idle":checkingFirmware()?"running":firmwareCheck.get();
        if(sub!="verify" && sub!="audit")return "error: firmware command";
        if(checkingFirmware()||zipBusy||jobRunning())return "error: busy";
        try {
            firmwareCheck=async(launch::async,[audit=sub=="audit"]()->string {
                try {return grafit::oem::inspect(grafit::fastboot::path,audit);}
                catch(const exception &e){return string("error: ")+e.what();}
            }).share();
            return "queued; use ukerec firmware status";
        }catch(const exception &){return "error: worker unavailable";}
    }
    if(group=="result")return lastServiceResult;
    if(group=="services" && (sub.empty()||sub=="status"))return serviceStatus();
    if(group=="services" && sub=="stop" && v.size()==2){
        if(netBusy||jobRunning()||serviceFiles||zipBusy)return "error: busy";
        if(netFd>=0){stopNetwork();go(Home);}
        return "stopped";
    }
    if((group=="cpu" && sub=="status") || (v.size()==1 &&
       (group=="log"||group=="power"||group=="mfetch"||group=="thermal"||group=="rotation")))
        return usbQuery(14,group);
    if(group=="diag"){
        string s=usbQuery(14,sub.empty()?"diag":sub);
        return s=="!"?"error: unknown diagnostic":s;
    }
    if(group=="display"){
        if(sub=="status"||sub.empty())return string(locked?"manual ":"auto ")+to_string(p.rot*90)+" scale="+to_string(scale*0.25)+
            " brightness="+to_string(health.brightness)+" timeout="+to_string(screenSeconds)+" panel="+(backlightOff?"off":"on")+
            " ambient="+(followLight && !lights.automatic() ? "waiting" : lights.ambient())+" lux="+lights.lux()+
            " hz="+to_string(p.mode.vrefresh)+" storage_gb="+to_string(total)+" used_gb="+to_string(used);
        if(sub=="hz" && v.size()==2){
            string result="current="+to_string(p.mode.vrefresh)+" available=";
            for(const auto &m:p.panelModes) if(m.vrefresh) result+=to_string(m.vrefresh)+" ";
            return result;
        }
        if((sub=="hz" || sub=="refresh-rate") && v.size()==3){
            for(int hz:Panel::rates) if(at(2)==to_string(hz)){
                dirty=true;
                return !backlightOff && p.setRate(hz) ? "ok" : "error: panel mode unavailable";
            }
            return "error: hz 60|90|120|144";
        }
        if(sub=="timeout" && v.size()==3){
            for(int t:timeouts)if(at(2)==to_string(t)){screenSeconds=t;dirty=true;return "ok";}
            return "error: timeout 0|15|30|60|120|300";
        }
        if(sub=="brightness" && v.size()==3){
            if(at(2)=="auto"){
                autoBrightness(true);
                return lights.automatic() ? "ok" : "ok: waiting for ambient sensor";
            }
            for(int i=5;i<=100;i++)if(at(2)==to_string(i))return brightness(i)?"ok":"error: backlight unavailable";
            return "error: brightness 5..100|auto";
        }
        if(sub=="rotate" && v.size()==3){
            if(at(2)=="auto"){locked=false;pendingRotation=-1;action(b,51,nullptr,nullptr);}
            else{
                const array<string,4> names={"0","90","180","270"};
                auto it=find(names.begin(),names.end(),at(2));
                if(it==names.end())return "error: rotation";
                locked=true;pendingRotation=int(it-names.begin());
            }
            dirty=true;return "ok";
        }
        if(sub=="scale" && v.size()==3){
            const array<string,7> names={"1.5","1.75","2","2.25","2.5","2.75","3"};
            auto it=find(names.begin(),names.end(),at(2));
            if(it==names.end())return "error: scale";
            scale=6+int(it-names.begin());dirty=true;return "ok";
        }
    }
    if(group=="cpu" && (sub=="auto"||sub=="save")){
        return action(b,sub=="auto"?85:86,nullptr,nullptr)?"error: policy refused":"ok";
    }
    const bool filesOnly=group=="files" && sub=="on";
    if(filesOnly && guest())return "error: Fedora account required";
    if(filesOnly && netFd>=0)return status(b,23)?"already running":"error: files unavailable";
    if(netFd<0 && (filesOnly || (group=="wifi"&&sub=="on"))){
        if(jobRunning()||zipBusy||checkingFirmware()||page==Details||page==Target||
            ((page==Manager||page==Backup) && (overlay!=Overlay::None || !clip.empty() ||
              !marked.empty() || !picked.empty() || heldId>=0 || dragging || imageMount)))
            return "error: finish the active job or pending file selection";
        switch(action(b,filesOnly?104:103,nullptr,nullptr)){
        case 0: break;
        case 9: return "error: another service owns the volume or layout is locked";
        case 13: return "error: serial owner is not a current Fedora administrator";
        case 16: return "error: release USB storage or finish file writes";
        default: return "error: service startup failed; check ukerec diag log";
        }
        if(page==Manager||page==Backup){
            // A different worker has its own open handles and directory stamps.
            forgetFiles();go(Home);
        }
        netClear();netFd=status(b,8);
        if(netFd<0)return "error: startup failed";
        netTab=0;netBusy=-1;sessionLive=false;dirty=true;
        offlineFiles=filesOnly;
        lastServiceResult="starting";
        return filesOnly?"starting; use ukerec files status":"starting; use ukerec wifi list";
    }
    if(group=="wifi"&&sub=="status")return netFd<0||offlineFiles?"off":netBusy==-1?"starting":usbQuery(14,"network");
    if(netFd<0)return "error: use ukerec files on or ukerec wifi on first";
    if(offlineFiles && (group=="ssh" || (group=="wifi" && sub!="on" && sub!="off" && sub!="profiles")))
        return "error: use ukerec wifi on first";
    if(group=="wifi"&&sub=="list"){
        string s;
        int i=0;
        for(auto &a:aps)s+=to_string(++i)+"  "+a[1]+"  "+a[2]+"MHz  "+a[3]+"%  "+a[4]+(a[5]=="1"?" connected":"")+(a[6]=="1"?" saved":"")+"\n";
        return s.empty()?(netBusy?"scanning":"no results"):s;
    }
    if(group=="ssh"&&sub=="status"){
        return remoteInfo.size()!=5?"off":remoteInfo[1]+"@"+remoteInfo[2]+":"+remoteInfo[3]+" "+remoteInfo[4];
    }
    if(group=="files" && netBusy==-1)return "error: file service starting";
    if(group=="files" && !status(b,23))return "error: file service unavailable";
    if(group=="files" && netBusy!=-1 && status(b,23) && page!=Transfer){
        auto call=[&](int op,string a={},string d={}){
            vector<char> out(262145);
            int rc=files(b,op,a.c_str(),d.c_str(),out.data(),out.size());
            return rc?"error: file errno "+to_string(rc):out[0]?string(out.data()):string("ok");
        };
        if(sub=="free" && v.size()<=3)return call(8,v.size()==3?v[2]:"home");
        if((sub=="status"||sub=="cancel") && v.size()==2){
            if(!serviceFiles)return fileResult;
            auto s=call(sub=="cancel"?10:9);
            if(s.starts_with("done")||s.starts_with("error:")){serviceFiles=false;fileResult=s;}
            return s;
        }
        if(sub!="ls" && (serviceFiles || (netBusy>=9 && netBusy!=19)))return "error: files busy";
        if((sub=="find"&&v.size()==4)||(sub=="hash"&&v.size()==3)){
            auto result=call(sub=="find"?12:13,v[2],at(3));
            if(result=="ok"){serviceFiles=true;fileResult="queued";return "queued; use ukerec wait files";}
            return result;
        }
        if((sub=="pull"||sub=="push")&&v.size()==4){
            if(sub=="push" && v[3]!="abort" && (v[3].starts_with("start")||v[3].starts_with("finish")) &&
                (health.capacity<40||health.cpuHot))return "error: check battery and temperature";
            return call(sub=="pull"?14:15,v[2],v[3]);
        }
        if(sub=="ls")return call(0,v.size()>2?v[2]:"home");
        if(sub=="mkdir"&&v.size()==3)return call(4,v[2]);
        if((sub=="cp"||sub=="mv"||sub=="chmod")&&v.size()==4){
            auto split=v[2].rfind('/');
            if(split==string::npos)return "error: expected home/path";
            auto listed=call(0,v[2].substr(0,split));
            if(listed.starts_with("error:"))return listed;
            auto result=call(sub=="cp"?1:sub=="mv"?2:5,v[2],v[3]);
            if(sub=="cp"&&result=="ok"){serviceFiles=true;fileResult="queued";}
            return result;
        }
        return "error: file command";
    }
    if(netBusy||fsState==2||zipBusy)return "error: busy; use ukerec jobs";
    auto queue=[&](int op,const string &arg=string())->string{
        if(arg.size()>512|| (guest() && !(op==2||op==3||op==6||op==7||op==19||op==70||op==71)))return "error: unavailable";
        netSend(op,arg);
        if(netBusy!=op)return "error: unavailable";
        shellOperation=op;lastServiceResult="running";return "queued; use ukerec result";
    };
    if(group=="install"&&sub=="check"){
        if(v.size()!=5||offlineFiles)return "error: wifi required, install check stable|dev plasma|gnome|mobile bash|fish|zsh";
        int lane=v[2]=="dev"?1:v[2]=="stable"?0:-1;
        int desktop=v[3]=="mobile"?2:v[3]=="gnome"?1:v[3]=="plasma"?0:-1;
        int sh=v[4]=="zsh"?2:v[4]=="fish"?1:v[4]=="bash"?0:-1;
        if(lane<0||desktop<0||sh<0)return "error: E_PROFILE";
        return queue(24,"v1 0 "+to_string(lane)+" "+to_string(desktop)+" "+to_string(sh)+" 0 0 0 0 0 0 0 0");
    }
    if(group=="network"&&sub=="reset"&&v.size()==3&&at(2)=="CONFIRM"&&serialLive&&!offlineFiles&&remoteInfo.empty())return queue(109);
    if(group=="wifi"){
        if(sub=="on")return offlineFiles?queue(70):"already running";
        if(sub=="off"&&v.size()==2)return offlineFiles?"already off":queue(71);
        if(sub=="profiles" && v.size()==2)return queue(65);
        if(sub=="reconnect"&&v.size()==3){
            for(size_t i=0;i<aps.size();++i)if(v[2]==to_string(i+1)&&aps[i][6]=="1")return queue(3,"0"+aps[i][0]);
            return "error: select saved index from wifi list";
        }
        if((sub=="hidden"||sub=="hidden-save") && v.size()==4 && !v[2].empty() && v[2].size()<=32)
            return queue(66,string(sub=="hidden"?"0":"1")+(v[2].size()<10?"0":"")+to_string(v[2].size())+v[2]+v[3]);
        if((sub=="dhcp"||sub=="forget") && v.size()==4 && v[3]=="CONFIRM" && v[2].size()==36)
            return queue(sub=="dhcp"?68:67,v[2]);
        if(sub=="static"&&v.size()==7&&v[6]=="CONFIRM"&&v[2].size()==36)
            return queue(69,v[2]+"|"+v[3]+"|"+v[4]+"|"+v[5]);
        if(sub=="scan")return queue(2);
        if((sub=="connect"||sub=="save")&&(v.size()==3||v.size()==4)){
            if(guest()&&sub=="save")return "error: temporary account";
            for(size_t i=0;i<aps.size();i++)if(v[2]==to_string(i+1))
                return queue(3,string(sub=="save"?"1":"0")+aps[i][0]+at(3));
            return "error: select index from ukerec wifi list";
        }
    }
    if(group=="ssh"){
        if(sub=="off")return queue(7);
        if(sub=="keys")return queue(6);
        if(sub=="password"&&((guest()&&at(2).size()>=12)||(!guest()&&v.size()==2)))return queue(19,at(2));
    }
    if(serviceFiles||page==Transfer)return "error: check ukerec files status";
    if(group=="check"&&sub=="packages")return queue(14);
    if(group=="check"&&sub=="system")return queue(13);
    if(group=="firmware" && sub=="stage"){
        if(v.size()!=4||at(3)!="CONFIRM")return "error: firmware stage RELEASE CONFIRM";
        if(serviceFiles||checkingFirmware()||guest())return "error: unavailable";
        for(const auto &pkg:grafit::oem::packages)
            if(at(2)==pkg.release)return queue(72,at(2));
        return "error: unsupported release";
    }
    if(group=="backup"){
        if(sub=="verify"&&(v.size()==2||v.size()==3))return queue(53,at(2));
        if(sub=="diff"&&v.size()==5&&v[2].find('|')==string::npos&&v[3].find('|')==string::npos)
            return queue(54,v[2]+"|"+v[3]+"|"+v[4]);
        if(sub=="browse"&&v.size()==4&&v[2].find('|')==string::npos)return queue(55,v[2]+"|"+v[3]);
        if(sub=="restore-file"&&v.size()==7&&v[5]=="CONFIRM"&&v[2].find('|')==string::npos&&
           v[3].find('|')==string::npos&&v[4].find('|')==string::npos)
            return queue(56,v[2]+"|"+v[3]+"|"+v[4]+"|"+v[6]);
        if(sub=="estimate"&&v.size()==2)return queue(57);
        if(sub=="resume"&&v.size()==3)return queue(58,"|"+v[2]);
        if(sub=="generations"&&v.size()==2)return queue(59);
        if(sub=="status")return queue(40);
        if(sub=="list")return queue(45);
        if(sub=="snapshots")return queue(50);
        if(sub=="snapshot"&&v.size()==3&&v[2]=="CONFIRM")return queue(51);
        if(sub=="clone"&&v.size()==4&&v[3]=="CONFIRM")return queue(52,v[2]);
        if((sub=="usb"||sub=="full"||sub=="incremental")&&v.size()==3)return queue(sub=="incremental"?42:41,"|"+v[2]);
        if(sub=="remote"&&v.size()==4)return queue(43,v[2]+"|"+v[3]);
    }
    if(group=="images"){
        if(sub=="list")return queue(4);
        if(sub=="download" && v.size()==3)
            for(auto &a:assets)if(v[2]==a[0])return queue(5,a[0]);
    }
    if(group=="update"){
        if(sub=="status")return queue(9);
        if(sub=="check")return queue(10);
        if((sub=="repair"||sub=="apply")&&v.size()==3&&at(2)=="CONFIRM")return queue(sub=="repair"?12:11);
    }
    return "error: ukerec help";
}
void pollService(){
    auto line=usbQuery(12);
    if(line.empty())return;
    auto v=fields(line,'\t');
    if(!v.empty() && v[0]=="reboot"){
        if(v.size()==2 && (v[1]=="targets"||v[1]=="help")){
            usbQuery(13,"system linux android A B recovery fastboot bootloader rescue poweroff\nUse reboot check TARGET. fastboot opens the bootloader.");
            return;
        }
        const bool check=v.size()>=2 && v[1]=="check";
        const size_t i=check?2:1;
        if(v.size()>i+1 || (v.size()>i && v[i].empty())){
            usbQuery(13,"error: reboot [check] [TARGET]");return;
        }
        const auto target=v.size()==i?string("system"):v[i];
        if(!serialLive||page==LockedScreen||jobLocked||page==Auth||page==Confirm||
           page==Planner||page==Transfer||page==Terminal||jobRunning()||checkingFirmware()||
           zipBusy||netBusy||serviceFiles||fsState==2){
            usbQuery(13,"error: unlock and finish active jobs first");return;
        }
        auto result=usbQuery(15,target);
        if(result=="!")result="error: reboot check failed";
        if(check||!result.starts_with("ready: ")){usbQuery(13,result);return;}
        lights.stop();
        if(usbQuery(13,"restarting: "+target)=="ok"){
            restarting();
            usbQuery(16,target);
            screenLock();
        }
        return;
    }
    auto result=dispatchService(v);
    for(auto &a:v)explicit_bzero(a.data(),a.size());
    explicit_bzero(line.data(),line.size());
    usbQuery(13,result);
}
