// SPDX-License-Identifier: MIT
// Include inside the Grafit fixture. The other endpoint is always synthetic.
{
    UI raw(p,&b);
    int sockets[2];
    assert(socketpair(AF_UNIX,SOCK_STREAM,0,sockets)==0);
    raw.netFd=sockets[0];
    auto tap=[&](int id,bool touch=true){
        raw.draw();
        for(auto &v:raw.buttons){
            assert(v.x>=0 && v.x+v.w<=raw.W && v.y>=0 && v.y+v.h<=raw.H);
            for(auto &w:raw.buttons) if(&v!=&w)assert(!v.hit(w.x+w.w/2,w.y+w.h/2));
        }
        for(auto button:raw.buttons) if(button.id==id){
            int x=button.x+button.w/2,y=button.y+button.h/2;
            raw.tap(x,y,true,touch);
            raw.tap(x,y,false,touch);
            return;
        }
        fprintf(stderr,"No raw button %d in %d, page %d\n",id,raw.vaultView,raw.page);
        abort();
    };
    auto exchange=[&](string frame,string reply){
        std::array<char,515> bytes{};
        auto received=recv(sockets[1],bytes.data(),bytes.size(),MSG_DONTWAIT);
        assert(received==int(frame.size())+3 && bytes[0]==48 &&
            string(bytes.data()+3,received-3)==frame && !raw.len && !raw.pass[0]);
        unsigned char header[]={0,static_cast<unsigned char>(reply.size()),0};
        assert(reply.size()<256 && write(sockets[1],header,3)==3 &&
            write(sockets[1],reply.data(),reply.size())==ssize_t(reply.size()));
        raw.netRead();
    };
    const string id="boot_a-0448d56c-0a4c-4b7f-9eaa-0ee503860f3e";
    for(bool turkish:{true,false})for(int rot:{0,1})for(int scale=6;scale<=12;++scale){
        p.rotate(rot);
        raw.tr=turkish;
        raw.scale=scale;
        raw.netTab=4;
        raw.go(Network);
        raw.vaultClear();
        tap(UI::VUsb);tap(UI::VRaw);tap(UI::VNext);tap(UI::VPrevious);
        tap(UI::VRow);
        assert(raw.vaultView==UI::VConfirm);
        tap(UI::VApply,false);
        assert(raw.page==Network && !raw.netBusy);
        tap(UI::VApply);
        raw.append("test raw | fixture");tap(Unlock);
        exchange("backup|boot_a|test raw | fixture",id+".ukeraw\nSHA-256 example");
        tap(UI::VDone);
        for(bool exportImage:{false,true}){
            tap(UI::VUsb);tap(UI::VRaw);tap(UI::VGenerations);
            exchange("list",id+"\t100663296");
            tap(UI::VRow);
            assert(raw.vaultView==UI::VRawImage);
            if(exportImage){
                tap(UI::VExtract);tap(UI::VApply,false);
                assert(raw.page==Network && !raw.netBusy);
                tap(UI::VApply);
            }else tap(UI::VVerify);
            raw.append("test raw | fixture");tap(Unlock);
            exchange((exportImage?"export|":"verify|")+id+"|test raw | fixture","checked");
            tap(UI::VDone);
        }
    }
    printf("PASS raw USB backup, verification, image export and touch guards at 28 settings\n");
    close(sockets[1]);close(sockets[0]);
    raw.netFd=-1;
    p.rotate(0);
}
