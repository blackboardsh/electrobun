#include "metal.mm"
#include <cassert>
#include <cstdio>
#include <chrono>
using Clock = std::chrono::steady_clock;
static double ms(Clock::time_point since) {
    return std::chrono::duration<double,std::milli>(Clock::now()-since).count();
}
int main(int argc,char **argv) {
    @autoreleasepool {
        auto d=MTLCreateSystemDefaultDevice();
        printf("Metal device %s, supportsRaytracing=%d, Apple9=%d\n", d.name.UTF8String,d.supportsRaytracing,[d supportsFamily:MTLGPUFamilyApple9]);
        if (!thunderRaySupported()) {
            assert(!thunderRayCreate(nullptr,0,nullptr,0,nullptr,0));
            puts("SKIP unsupported device");
            return 77;
        }
        if (argc==2) {
            auto cap=[MTLCaptureDescriptor new];
            cap.captureObject=d;
            cap.destination=MTLCaptureDestinationGPUTraceDocument;
            cap.outputURL=[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
            NSError *error=nil;
            if (![MTLCaptureManager.sharedCaptureManager startCaptureWithDescriptor:cap error:&error]) {
                NSLog(@"%@",error);
                return 2;
            }
        }
        NSData *src=[NSData dataWithContentsOfFile:@"query.metal"];
        float v[]={0,0,0, 1,0,0, 0,1,0};
        uint32_t idx[]={0,1,3};
        auto make=[&]{return thunderRayCreate(v,3,idx,3,(const char*)src.bytes,src.length);};
        assert(!make());
        idx[2]=2;
        auto start=Clock::now();
        auto s=make();
        assert(s && !thunderRayDispatch(s,1));
        printf("compile + BLAS %.3f ms\n",ms(start));
        float transforms[]={1,0,0,0,1,0,0,0,1,0,0,2, 1,0,0,0,1,0,0,0,1,0,0,5};
        auto mesh=s->mesh;
        for(int pass=0;pass<2;pass++){
            transforms[21]=2*pass;
            start=Clock::now();
            assert(thunderRayInstances(s,transforms,2) && s->mesh==mesh);
            printf("TLAS %.3f ms\n",ms(start));
            float singular[12]={};
            assert(!thunderRayInstances(s,singular,1));
            float io[4][8]={{-1,0,0},{.25,.25,0},{.25,.25,3},{2.2,.3,0}};
            assert(!thunderRayTransfer(s,io,4,1));
            assert(thunderRayTransfer(s,io,sizeof(io),1));
            start=Clock::now();
            assert(thunderRayDispatch(s,4));
            printf("dispatch + wait %.3f ms\n",ms(start));
            assert(thunderRayTransfer(s,io,sizeof(io),0));
            for(int i=0;i<4;i++){
                auto p=io[i];
                printf("query %d: %g distance %g primitive %g instance %g uv %g,%g\n",i,p[0],p[1],p[2],p[3],p[4],p[5]);
                if (!i || (i==2 && pass) || (i==3 && !pass)) {assert(!p[0]);continue;}
                assert(p[0]==1 && p[1]==(i==3?5:2) && p[2]==0 && p[3]==(i==1?0:1));
                assert(fabs(p[4]-(i==3?.2:.25))<1e-5 && fabs(p[5]-(i==3?.3:.25))<1e-5);
            }
        }
        thunderRayDestroy(s);
        src=[NSData dataWithContentsOfFile:@"shadows.metal"];
        s=make();
        assert(s && thunderRayInstances(s,transforms,2));
        assert(thunderRayDispatch(s,128*72));
        static float vertices[128*72][6][7];
        assert(thunderRayTransfer(s,vertices,sizeof(vertices),0));
        unsigned lit=0, shaded=0;
        for (auto &tile:vertices) {
            assert(tile[0][3]==1 && tile[5][3]==1);
            if (tile[0][4]>.081f) lit++;
            else shaded++;
        }
        printf("shadow pixels: %u lit, %u shaded\n",lit,shaded);
        assert(lit && shaded);
        thunderRayDestroy(s);
        if(argc==2) [MTLCaptureManager.sharedCaptureManager stopCapture];
        puts("PASS");
    }
}
