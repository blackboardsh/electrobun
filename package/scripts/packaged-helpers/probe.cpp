#include <windows.h>
#include <cstdio>
#include <string>
void trial(wchar_t** args, int flag, bool task, int parent, bool hold) {
  std::wstring line=std::wstring(L"\"")+args[1]+L"\" \""+args[2]+L"\"";
  SECURITY_ATTRIBUTES sa={sizeof(sa),nullptr,TRUE};
  HANDLE r,w,i,iw;
  if(!CreatePipe(&r,&w,&sa,0) || !CreatePipe(&i,&iw,&sa,0)) exit(10);
  SetHandleInformation(r,HANDLE_FLAG_INHERIT,0);
  SetHandleInformation(iw,HANDLE_FLAG_INHERIT,0);
  STARTUPINFOW s={};
  s.cb=sizeof(s);s.hStdOutput=w;s.hStdError=w;s.hStdInput=i;
  s.dwFlags=STARTF_USESTDHANDLES|STARTF_USESHOWWINDOW;
  s.wShowWindow=SW_HIDE;
  PROCESS_INFORMATION child={};
  wchar_t empty[2]={0,0};
  wchar_t root[2048]={}; GetWindowsDirectoryW(root,2047);
  std::wstring block=std::wstring(L"SystemRoot=")+root;
  block.push_back(0);
  HANDLE job=nullptr;
  if(task){
    job=CreateJobObjectW(nullptr,nullptr); JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit={};
    limit.BasicLimitInformation.LimitFlags=JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if(!job || !SetInformationJobObject(job,JobObjectExtendedLimitInformation,&limit,sizeof(limit)))exit(11);
  }
  if(!CreateProcessW(args[1],line.data(),nullptr,nullptr,TRUE,CREATE_UNICODE_ENVIRONMENT|CREATE_SUSPENDED|flag,
      parent==2?nullptr:(parent==1?block.data():empty),args[3],&s,&child))exit(12);
  CloseHandle(w);CloseHandle(i);
  if(!hold)CloseHandle(iw);
  if(task && !AssignProcessToJobObject(job,child.hProcess)){TerminateProcess(child.hProcess,13);exit(13);}
  if(ResumeThread(child.hThread)==DWORD(-1))exit(14);
  if(WaitForSingleObject(child.hProcess,6000)!=WAIT_OBJECT_0)TerminateProcess(child.hProcess,15);
  DWORD code=0,count=0;GetExitCodeProcess(child.hProcess,&code);
  CloseHandle(child.hThread);CloseHandle(child.hProcess);
  if(job)CloseHandle(job);
  if(hold)CloseHandle(iw);
  char buffer[321]={};
  ReadFile(r,buffer,320,&count,nullptr);CloseHandle(r);
  for(DWORD j=0;j<count;++j)if(buffer[j]==10||buffer[j]==13)buffer[j]=' ';
  printf("PROBE flags=%08x job=%d env=%d hold=%d exit=%08lx bytes=%lu msg=%s\n",flag,task,parent,hold,code,count,buffer);
}
int wmain(int argc,wchar_t** args) {
  if(argc!=4)return 2;
  for(int flag:{int(CREATE_NO_WINDOW),0,int(CREATE_NEW_CONSOLE)})for(int env=0;env<3;++env)
    for(int job=0;job<2;++job)for(int hold=0;hold<2;++hold)trial(args,flag,job,env,hold);
  return 0;
}
