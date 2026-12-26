// SPDX-License-Identifier: MIT
// The command surface shares the same network, file and governor implementations
// as the panel. There is no command interpreter in the privileged process.
string lastServiceResult="idle";
int shellOperation=0, pendingRotation=-1;
bool serviceFiles=false;
string serviceStatus(){
    return "SERVICE       PRIORITY  STATE\n"
        "safety        critical  running\n"
        "display       high      "+to_string(p.rot*90)+" degrees\n"
        "serial        high      "+(serialLive?string("running"):string("off"))+
        "\nwifi          normal    "+(netFd<0?"off":netBusy==-1?"starting":"running")+
        "\nssh           normal    "+(remoteInfo.empty()?"off":remoteInfo[0]=="1"?"password + keys":"keys")+
        "\nfiles         normal    "+(serviceFiles?"transferring":b&&status(b,23)?"ready":"idle")+
        "\nmaintenance   low       "+(netBusy?"operation "+to_string(netBusy):"idle");
}
string dispatchService(const vector<string>& v){
    if(v.empty()||!b||page==LockedScreen||jobLocked)return "error: locked";
    auto at=[&](size_t n){return n<v.size()?v[n]:string();};
    const auto &group=v[0];
    const auto sub=at(1);
    if(group=="ps"||group=="jobs"||group=="status")return serviceStatus();
    if(group=="result")return lastServiceResult;
    if(group=="services")return serviceStatus();
    if(group=="diag"){
        string s=usbQuery(14,sub.empty()?"diag":sub);
        return s=="!"?"error: unknown diagnostic":s;
    }
    if(group=="display"){
        if(sub=="status"||sub.empty())return string(locked?"manual ":"auto ")+to_string(p.rot*90)+" scale="+to_string(scale*0.25);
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
    if(group=="wifi"&&sub=="on"){
        if(netFd>=0)return "already running";
        if(jobRunning()||serviceFiles||action(b,103,nullptr,nullptr))return "error: close conflicting file operations or unlock";
        netClear();netFd=status(b,8);
        if(netFd<0)return "error: startup failed";
        netTab=0;netBusy=-1;sessionLive=false;dirty=true;
        lastServiceResult="starting";return "starting; use ukerec wifi list";
    }
    if(group=="wifi"&&sub=="status")return netFd<0?"off":netBusy==-1?"starting":usbQuery(14,"network");
    if(netFd<0)return "error: use ukerec wifi on first";
    if(group=="wifi"&&sub=="list"){
        string s;
        int i=0;
        for(auto &a:aps)s+=to_string(++i)+"  "+a[1]+"  "+a[2]+"MHz  "+a[3]+"%  "+a[4]+(a[5]=="1"?" connected":"")+(a[6]=="1"?" saved":"")+"\n";
        return s.empty()?(netBusy?"scanning":"no results"):s;
    }
    if(group=="ssh"&&sub=="status"){
        return remoteInfo.size()!=5?"off":remoteInfo[1]+"@"+remoteInfo[2]+":"+remoteInfo[3]+" "+remoteInfo[4];
    }
    if(group=="files" && netBusy!=-1 && status(b,23) && page!=Transfer){
        auto call=[&](int op,string a={},string d={}){
            vector<char> out(262145);
            int rc=files(b,op,a.c_str(),d.c_str(),out.data(),out.size());
            return rc?"error: file errno "+to_string(rc):out[0]?string(out.data()):string("ok");
        };
        if(sub=="status"||sub=="cancel"){
            auto s=call(sub=="cancel"?10:9);
            if(s.starts_with("done")||s.starts_with("error:"))serviceFiles=false;
            return s;
        }
        if(sub=="ls")return call(0,v.size()>2?v[2]:"home");
        if(sub=="mkdir"&&v.size()==3)return call(4,v[2]);
        if((sub=="cp"||sub=="mv")&&v.size()==4){
            auto split=v[2].rfind('/');
            if(split==string::npos)return "error: expected home/path";
            auto listed=call(0,v[2].substr(0,split));
            if(listed.starts_with("error:"))return listed;
            auto result=call(sub=="cp"?1:2,v[2],v[3]);
            serviceFiles|=sub=="cp"&&result=="ok";return result;
        }
        return "error: file command";
    }
    if(netBusy||jobRunning()||zipBusy)return "error: busy; use ukerec jobs";
    auto queue=[&](int op,const string &arg=string())->string{
        if(arg.size()>512|| (guest() && !(op==2||op==3||op==6||op==7||op==19)))return "error: unavailable";
        netSend(op,arg);
        if(netBusy!=op)return "error: unavailable";
        shellOperation=op;lastServiceResult="running";return "queued; use ukerec result";
    };
    if(group=="wifi"){
        if(sub=="off"){
            if(serviceFiles)return "error: check ukerec files status";
            endSession();go(Home);return "stopped";
        }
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
    if(serviceFiles)return "error: check ukerec files status";
    if(group=="backup"){
        if(sub=="status")return queue(40);
        if(sub=="list")return queue(45);
        if(sub=="snapshots")return queue(50);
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
        if((sub=="repair"||sub=="apply")&&at(2)=="CONFIRM")return queue(sub=="repair"?12:11);
    }
    return "error: ukerec help";
}
void pollService(){
    auto line=usbQuery(12);
    if(line.empty())return;
    auto v=fields(line,'\t');
    auto result=dispatchService(v);
    for(auto &a:v)explicit_bzero(a.data(),a.size());
    explicit_bzero(line.data(),line.size());
    usbQuery(13,result);
}
