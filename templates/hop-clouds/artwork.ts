/*
Cloud Lab — https://github.com/lovisdotio/cloud-lab
Revision ca81df11147cdfc32b9a65cac83fc8c7dc6e5ba3
MIT License

Copyright (c) 2026 Lovis Odin

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/
export const volume = `// Shared by the volume builders and the camera pass.
precision highp float;
precision highp sampler3D;
precision highp sampler2D;
uniform sampler3D cells, form, field, lighting;
uniform vec3 span, origin, offset, sun;
uniform float extinction, erosion;
uniform int kind;
bool blanket(){return kind==5||kind==7;}
float textureStrength(){
  if(kind==3)return .132;
  if(kind==2)return .55;
  if(kind==4)return .305;
  return 1.;
}
const vec3 UP=vec3(0.,1.,0.);
float sat(float v){return clamp(v,0.,1.);}
vec4 noise3(vec3 p){return textureLod(cells,p+offset,0.);}
vec3 coord(vec3 p){return (p-origin)/span+.5;}
vec3 world(vec3 uv){return (uv-.5)*span+origin;}
float mask(float d){return smoothstep(-.018,.181,d);}
float cell(vec4 a){return dot(a.gba,vec3(.64,.265,.095))-.485;}
float macro(vec3 p){
  return (textureLod(form,coord(p),0.).x-.5)*1.68;
}
float structure(vec3 p){
  float base=macro(p);
  if(base<-.61&&kind!=7&&kind!=6&&kind!=2&&kind!=3)return -.5;
  vec4 m=noise3(p*.077);
  vec4 a=noise3(.147*p+.064*(m.brg-.5));
  vec4 b=noise3(.359*p+.046*(a.rab-.5));
  vec4 c=noise3(.782*p+.041*(b.rga-.5));
  if(kind==2){
    float curve=.24*sin(.75*p.x+.48*p.z+offset.z*4.)+.27*sin(p.z*.8);
    vec3 pos=p-vec3(0.,curve+.13*p.x-.019*p.x*p.x,.21*p.x);
    vec4 tails=noise3(pos*vec3(.052,.61,.239)+.069*(m.rga-.5));
    vec4 fibres=noise3(pos*vec3(.076,1.41,.61)+.041*(tails.rgb-.5));
    float lines=.48*(tails.r-.5)+.26*cell(tails)+.18*cell(fibres)+.16*(fibres.r-.5);
    return .44*macro(pos+.31*(m.brg-.5))+erosion*lines-.131;
  }
  if(kind==3){
    vec3 q=p;
    q.y+=.019*p.x*p.x+.01*p.z*p.z+.032*sin(p.x*1.72+offset.y*6.);
    float d=macro(q+.09*(a.rgb-.5));
    return d+erosion*(.079*(m.r-.5)+.049*cell(b)+.033*cell(c));
  }
  if(kind==4){
    return macro(p+.235*(m.gbr-.5)+.133*(a.rgb-.5))+
           .25*(m.r-.5)+erosion*(.106*cell(a)+.06*cell(b)+.053*cell(c));
  }
  vec3 q=p+.49*(a.rbg-.5)+.28*(m.gbr-.5);
  float d=macro(q);
  if(kind==6){
    vec2 axis=p.xz-vec2(-1.04+p.y*.24,-.23)+.44*(m.gb-.5);
    float radius=length(axis*vec2(.96,1.14));
    float spin=atan(axis.y,axis.x)+offset.x*6.28;
    float band=p.y+.17*radius+.39*sin(spin*2.+radius*.61)+.49*(m.r-.5);
    float shelf=.32-abs(fract(.81*band+.13*sin(spin))-.5);
    float wall=1.67+.96*p.y+.79*sin(band*4.9)+.63*sin(spin*3.-p.y)+.53*(a.g-.5)-radius;
    float lathe=min(min(wall,.65*shelf),min(p.y-1.27,6.2-p.y));
    d=max(d-.28,lathe*2.32);
    return d+.38*(a.r-.5)+erosion*(.28*cell(b)+.182*cell(c)+.21*(b.r-.5)-.018);
  }
  if(kind==7){
    float sea=1.26+1.22*(m.r-.5)+.91*cell(a)-p.y;
    d=max(d,min(sea,p.y+.6));
  }
  if(kind==1&&p.y>7.){
    vec4 ice=noise3(p*vec3(.038,.58,.21)+.044*(a.grb-.5));
    d+=smoothstep(7.,8.3,p.y)*(.53*(ice.r-.5)+.39*cell(ice));
  }
  d+=.58*(m.r-.5)+.52*cell(a)+.23*(a.r-.5);
  d+=erosion*(.43*cell(b)+.275*cell(c)+.24*(b.r-.5)-.045);
  if(kind!=0)return min(d,p.y+.08+.14*(m.g-.5)+.15*cell(b));
  // Dry air entrained between rising columns leaves irregular, connected
  // low-density pockets. They admit sunlight well inside the formation.
  vec3 axis=vec3(.48+.27*sin(1.8*p.z+offset.y*5.),
                 1.99+.24*sin(1.47*p.z+.3)+.15*p.x,0.);
  vec2 gap=(p.xy-axis.xy)+.57*(m.br-.5)+.33*(a.rb-.5);
  float ch=length(gap*vec2(.91,1.24))-.54-.18*sin(p.z*2.1+offset.x*6.);
  float cleft=length(vec2(p.y-axis.y+.26*(a.g-.5),p.z-.6*p.x+.34*(m.r-.5)))-.48;
  d=min(d,min(ch,cleft)+.56*(a.r-.5)+.31*cell(b)+.17*cell(c));
  // The condensation level flattens only the underside.
  d=min(d,p.y+.095+.18*(m.g-.5)+.11*cell(b));
  return d;
}
`
export const bake = `uniform vec3 texel;
uniform float slice;
layout(location=0) out vec4 a;
layout(location=1) out vec4 b;
layout(location=2) out vec4 c;
layout(location=3) out vec4 d;

#ifdef BUILD_FIELD
vec4 sampleVolume(vec3 uv){
  float f=structure(world(uv));
  vec3 edge=abs(uv-.5);
  float wall=blanket()?edge.y:max(max(edge.x,edge.z),edge.y);
  f=mix(f,-.5,smoothstep(.456,.498,wall));
  return vec4(sat(f+.5),mask(f),0.,1.);
}
#else
float densityAt(vec3 uv,float lod){
  return textureLod(field,uv,lod).g;
}
vec4 sampleVolume(vec3 uv){
  // Exponentially expanding light cone, evaluated even in clear air. Its
  // shadow footprint is later integrated along the line of sight for shafts.
  vec3 v=uv, dir=sun/span;
  float tau=0., s=.063;
  for(int i=0;i<15;++i){
    tau+=s*densityAt(uv+dir*(.49*s),max(0.,float(i)*.28-.8));
    if(tau*extinction>85.)break;
    uv+=dir*s;
    s*=1.304;
  }
  tau*=extinction;
  // Elevation-dependent ambient occlusion from a widening sky cone.
  vec3 up=UP/span;
  float cover=.31*densityAt(v+up*.11,1.)+.30*densityAt(v+up*.32,2.)
             +.23*densityAt(v+up*.74,3.)+.16*densityAt(v+up*1.54,4.);
  float openSky=exp(-3.8*cover);
  float mass=densityAt(v,1.);
  float reflected=mass*(exp(-.21*tau)*.67+.33*exp(-.047*tau));
  // Side and lower hemisphere visibility keeps the underside modelled
  // when the upper cone is completely blocked by a thick cloud deck.
  vec3 side=normalize(vec3(sun.x,.001,sun.z))/span;
  float lower=.26*densityAt(v-up*.12,1.)+.28*densityAt(v-up*.29,2.)
      +.24*densityAt(v+side*.38-up*.16,2.)+.22*densityAt(v+side*.89-up*.3,3.);
  return vec4(1./(1.+.24*tau),openSky,reflected,exp(-4.15*lower));
}
#endif
void main(){
  vec3 v=vec3(gl_FragCoord.xy,slice+.5)*texel;
  a=sampleVolume(v);
  v.z+=texel.z;b=sampleVolume(v);
  v.z+=texel.z;c=sampleVolume(v);
  v.z+=texel.z;d=sampleVolume(v);
}
`
export const trace = `uniform vec2 resolution,angles,subpixel;
uniform vec3 eye, zenith,horizon,below,direct,sky,bounce;
uniform float fov, seconds, scattering, rays, haze, halo, exposure, sequence, blend;
uniform sampler2D history;
uniform int quality, diagnostic;
uniform float reveal, cutPlane, roll;
uniform vec3 flow; // horizontal shear, thermal lift, vorticity

out vec4 frag;

// A soft horizon through the entire lower hemisphere. No surface intersection.
vec3 skyLight(vec3 ray,float mu,out vec3 air){
  float y=ray.y+.047;
  float fall=sqrt(.0009+y*y);
  vec3 high=mix(zenith,horizon,exp(-9.1*fall));
  vec3 low=mix(below,horizon,exp(-6.5*fall));
  vec3 color=mix(low,high,smoothstep(-.09,.06,y));
  float a=max(.0,1.-mu);
  vec3 haloColor=direct*halo;
  color+=haloColor*(.028*exp(-4.9*a)+.152*exp(-30.*a));
  // Wind-streaked vapour at the tropopause. Project a thin shell onto
  // the view sphere, with smooth coordinates even below the horizon.
  vec3 uv=ray*vec3(1.16,5.7,1.85)+eye*.011-vec3(seconds*.00027,0.,0.);
  vec4 a0=noise3(uv*.51);
  vec4 a1=noise3(uv*1.45+.23*(a0.rga-.5));
  vec4 a2=noise3(uv*4.7+.19*(a1.rbg-.5));
  float vapour=smoothstep(.52,.81,a0.r*.53+a1.r*.29+a2.r*.18);
  color+=vapour*(.028+halo*.018)*(direct*.33+sky)*(.43+.57*exp(-9.*abs(y)));
  air=color;
  color+=haloColor*(.34*exp(-170.*a)+1.5*exp(-1470.*a)+7.*exp(-14500.*a));
  float moon=1.-smoothstep(.38,.63,direct.r);
  float disk=smoothstep(.99997-moon*.000076,.999984-moon*.000076,mu);
  return color+direct*42.*disk;
}

// Keep advection bounded. Eddy phases, condensation and edge peel continue
// independently at three scales. The density and light cache move together.
vec3 advect(vec3 p){
  float h=coord(p).y;
  float t=seconds*.018;
  vec3 q=p;
  // Sample backwards along a sheared streamline. Open decks can advect
  // indefinitely, isolated towers taper to zero displacement at the walls.
  float drift=blanket()?t*1.6:sin(t)*.84;
  q.x-=flow.x*drift*(.1+h*h);
  float spin=flow.z*(kind==6?.74:.23)*sin(t*.86)*(.4+.7*h);
  if(kind==6)spin+=.074*sin(.007*seconds+p.y*.25);
  q.xz=mat2(cos(spin),-sin(spin),sin(spin),cos(spin))*q.xz;
  vec4 w=noise3(q*.126+seconds*vec3(-.0011,-.00053,.00034));
  float billow=sin(t*1.27+.54*q.x+.75*q.z)-sin(.54*q.x+.75*q.z);
  float layer=kind==3?.33:kind==4?-.52:1.;
  q.y-=layer*flow.y*(.22*sin(t*1.67)*(.5+w.r)+.142*billow)*smoothstep(.05,.52,h);
  q+=textureStrength()*(.174+.21*flow.z*sin(.68*t))*(w.rgb-.5);
  q.x+=.09*sin(.017*seconds+.8*p.y);
  if(blanket())q.y+=.34*sin(q.x*.43+q.z*.13+seconds*.002);
  vec3 edge=abs(coord(p)-.5);
  float wall=blanket()?edge.y:max(max(edge.x,edge.y),edge.z);
  return mix(q,p,smoothstep(.396,.499,wall));
}
float boundary(vec3 p,float d,bool fine){
  vec3 scroll=seconds*vec3(-.0031,-.0018,.00048);
  if(kind==2){
    p.y-=.24*sin(.75*p.x+.48*p.z+offset.z*4.)+.13*p.x-.019*p.x*p.x;
    p*=vec3(.082,1.73,.62);
  }
  vec4 a=noise3(p*1.48+scroll);
  vec4 b=noise3(p*3.84+.047*(a.brg-.5)+scroll*1.72);
  float ripple=.207*cell(a)+.101*(a.r-.5)+.096*cell(b);
  if(fine){
    vec4 c=noise3(p*9.5+.052*(b.rab-.5)+scroll*2.96);
    ripple+=.052*cell(c)+.029*(c.r-.5);
  }
  return d+erosion*ripple*textureStrength();
}

float forwardPhase(float mu,float g){
  float d=1.+g*g-2.*g*mu;
  return (1.-g*g)/(d*sqrt(d));
}
vec3 scatter(vec3 p,float mu,float k,float phase){
  vec3 uv=coord(p);
  vec3 dir=sun/span;
  // Resolve the first two hundred metres at the actual erosion frequency.
  vec3 nearP=p+.035*sun;
  float d=textureLod(field,coord(nearP),0.).r-.5;
  if(quality>0&&abs(d)<.28)d=boundary(nearP,d,false);
  float k1=mask(d);
  float k2=textureLod(field,uv+.128*dir,0.).g;
  vec4 cache=textureLod(lighting,uv+.205*dir,0.);
  float tau=(.014*k+.063*k1+.128*k2)*extinction
            +(1./max(.022,cache.r)-1.)/.24;
  float h=sat((p.y+.22)/(origin.y*2.2));
  vec4 aperture=textureLod(lighting,uv,0.);
  float openSky=aperture.g;
  // Successive orders have shorter effective optical paths and broader lobes.
  float beam=phase*exp(-tau);
  float multiple=(.406+.103*mu)*exp(-.32*tau)+(.221+.02*mu)*exp(-.094*tau)+.068*exp(-.034*tau);
  // Irradiance from illuminated neighbours at two radii. The B channel
  // contains the product of occupied fraction and outgoing radiance.
  vec4 local=textureLod(lighting,uv,2.);
  vec4 wide=textureLod(lighting,uv+UP*.042,3.6);
  float indirect=local.b*.31+wide.b*.52;
  vec3 fill=sky*(.038+.095*h+(.16+.34*h)*openSky)+bounce*(.245+.19*(1.-h));
  float baseLight=kind==4?1.06:kind==6?.73:.24;
  fill+=aperture.a*baseLight*(bounce*.76+direct*.041+sky*.092);
  vec3 reflected=direct*(multiple+indirect)+fill;
  // In frontal light, leave headroom for surface relief. Broadly occluded
  // pockets collect less diffuse light than the sun-facing ridges.
  float back=smoothstep(.03,.91,-mu);
  float relief=mix(.42,1.,openSky);
  float shoulder=mix(1.,.49*relief+.06,back);
  return (direct*beam+scattering*reflected*(diagnostic==4&&gl_FragCoord.x<resolution.x*reveal?0.:1.))*shoulder;
}

vec2 intersect(vec3 p,vec3 rd){
  vec3 r=mix(vec3(-1.),vec3(1.),step(0.,rd))/max(abs(rd),vec3(1e-6));
  vec3 box=span;
  if(blanket())box.xz=vec2(140.);
  vec3 a=(origin-.5*box-p)*r, b=(origin+.5*box-p)*r;
  vec3 lo=min(a,b),hi=max(a,b);
  return vec2(max(0.,max(lo.x,max(lo.y,lo.z))),min(hi.x,min(hi.y,hi.z)));
}

vec3 integrate(vec3 rd,float mu,float jitter,vec3 background,vec3 air,out float transmittance){
  vec2 bounds=intersect(eye,rd);
  float limit=max(length(origin-eye)+.54*length(span),1.);
  if(blanket()){
    limit=42.;
    bounds.y=min(bounds.y,limit);
  }
  float phase=.22+.335*forwardPhase(mu,.64)+.043*forwardPhase(mu,.89)+.13*forwardPhase(mu,-.28);
  float T=1.;
  vec3 sum=vec3(0.);
  float t=bounds.x;
  float stepSize=quality==2?.023:quality==1?.045:.062;
  float first=0.;
  // At the finest step the longest diagonal takes ~930 intervals.
  // Preserve coverage even for a ray starting inside the volume.
  for(int i=0;i<1024;++i){
    if(t>=bounds.y||T<.004)break;
    float ds=stepSize*(.55+.45*smoothstep(.0,.72,t)+.04*t);
    if(blanket())ds+=max(.0,t-6.)*.019;
    vec3 p=advect(eye+(t+jitter*ds)*rd);
    float d=textureLod(field,coord(p),0.).r-.5;
    float skirt=.15*textureStrength()*min(1.48,erosion*.74);
    if(d< -skirt-.016){
      // After erosion and advection d is not a safe distance. Skipping
      // ahead can cross a thin wisp and shift every subsequent sample.
      t+=ds;
      continue;
    }
    if(d<.39)d=boundary(p,d,quality>0);
    float k=mask(d);
    if(k>.0002){
      vec3 light=scatter(p,mu,k,phase);
      // Resolve depth inside saturated fog with a short near-field fade.
      // It keeps eddies visible while flying a few metres from a dense lobe.
      float local=k;
      if(t<1.4){
        vec4 eddy=noise3(p*.93-seconds*.001);
        float wet=smoothstep(.12,.84,.62*eddy.r+.38*eddy.b);
        float nearFade=smoothstep(.16,1.4,t);
        local*=mix(.024+.14*wet,1.,nearFade);
        light*=mix(.54+wet*.87,1.,nearFade);
      }
      float w=T*(1.-exp(-local*extinction*ds));
      first+=w*t;
      sum+=w*light;
      T-=w;
    }
    t+=ds;
  }
  T*=smoothstep(.004,.008,T);
  transmittance=T;
  float travel=first+T*limit;
  float fog=1.-exp(-.0062*haze*travel);
  if(blanket())fog=1.-(1.-fog)*(1.-smoothstep(7.,38.,travel));
  vec3 rad=mix(sum,air*(1.-T),fog)+T*background;
  // Sample actual sun visibility along the camera ray in unoccupied air.
  float len=min(23.,travel);
  if(len>.0&&rays>0.){
    float occluded=0.;
    int n=quality==2?28:quality==1?16:13;
    for(int i=0;i<28;++i){
      if(i>=n)break;
      vec3 q=eye+len*((float(i)+jitter)/float(n))*rd;
      vec2 interval=intersect(q,sun);
      if(interval.x>=interval.y)continue;
      vec3 uv=coord(advect(q+sun*interval.x));
      float visibility=textureLod(lighting,uv,.0).r;
      occluded+=(1.-visibility*visibility)*exp(-.093*interval.x);
    }
    float path=occluded*len/float(n);
    float strength=rays*haze*path;
    float forward=pow(max(0.,mu),8.);
    rad*=exp(-min(1.37,strength*(.079+forward*.103)*(.66+.34*T)));
    rad+=direct*rays*haze*(.0003+.0056*forward)
           *max(0.,len-path)*exp(-.086*path);
  }
  return rad;
}

vec3 labBackground(){
  vec2 xy=gl_FragCoord.xy/resolution, p=(xy-.5)*vec2(resolution.x/resolution.y,1.);
  float dots=1.-smoothstep(.4,1.24,length(mod(gl_FragCoord.xy,28.)-14.));
  float g=exp(-3.7*dot(p,p));
  return vec3(.015,.026,.051)+vec3(.031,.075,.104)*g+vec3(.11,.15,.18)*dots*.70;
}

// SDF isopleths, clipped voxel sections and irradiance with light paths.
vec3 inspectVolume(vec3 rd,float jitter){
  vec2 hit=intersect(eye,rd);
  float t=hit.x,T=1.;
  vec3 result=vec3(0.);
  vec3 cyan=vec3(.16,.7,.99),ivory=vec3(.85,.99,1.),gold=vec3(1.,.42,.095);
  vec3 start=eye;
  float plane=origin.z+(cutPlane-.5)*span.z;
  float crossing=abs(rd.z)>.0001?(plane-eye.z)/rd.z:-1.;
  vec3 hitP=eye+rd*crossing;
  bool cut=diagnostic==2&&cutPlane>0.;
  if(cut&&rd.z>0.)t=max(t,crossing);
  if(cut&&rd.z<0.)hit.y=min(hit.y,crossing);
  vec3 beamDir=normalize(cross(sun,vec3(0.,0.,1.))+vec3(1e-7));
  float q=dot(beamDir,eye-origin);
  float b=dot(beamDir,rd);
  for(int i=0;i<282;i++){
    if(t>=hit.y||T<.006||t>39.)break;
    vec3 v=eye+rd*t;
    if(diagnostic==1){
      float d=macro(v);
      if(d>-.002){
        vec2 e=vec2(.039,0.);
        vec3 n=normalize(vec3(macro(v-e.xyy)-macro(v+e.xyy),
                    macro(v-e.yxy)-macro(v+e.yxy),macro(v-e.yyx)-macro(v+e.yyx))+1e-6);
        float rim=pow(1.-abs(dot(rd,n)),2.);
        float width=max(.002,t/resolution.y)*1.16;
        float h=v.y+.03*v.z;
        float curve=abs(fract(h*12.+.5)-.5)/12.;
        float isoline=1.-smoothstep(width*.11,width*.88,curve);
        float major=1.-smoothstep(width*.18,width,abs(fract(3.*h+.5)-.5)/3.);
        float intensity=pow(max(.0,.5+.5*dot(n,normalize(vec3(.33,.72,-.7)))),2.);
        float edge=exp(-abs(v.y-origin.y-(cutPlane-.5)*span.y)*10.);
        vec3 tint=mix(cyan,ivory,intensity);
        vec3 lit=tint*(.038+intensity*.21+rim*.44)
          +mix(tint,gold,edge)*(isoline*(.5+.37*intensity)+.46*major)+gold*edge*(.65+.3*rim);
        result=lit;T=0.;break;
      }
      t+=max(.003,-d*.65);
      continue;
    }
    float ds=.037+.002*t;
    vec3 p=advect(v+jitter*ds*rd);
    vec3 uv=coord(p);
    float d=textureLod(field,uv,0.).r-.5;
    if(diagnostic==2&&d<-.24){t+=max(ds,-d*.45);continue;}
    if(abs(d)<.35)d=boundary(p,d,true);
    float k=mask(d);
    vec4 cache=textureLod(lighting,uv,0.);
    float depth=(1./max(.015,cache.r)-1.)/.24;
    float vis=exp(-.21*depth);
    vec3 c;
    float tau;
    if(diagnostic==2){
      float rim=smoothstep(.0,.32,d);
      c=mix(cyan*.45,ivory,rim)*(.67+.81*vis);
      c+=gold*.42*cache.b;
      tau=k*ds*1.35;
    }else{
      // A sheet of parallel test rays in the plane spanned by the sun
      // and its projected normal. Beam energy is the cached transmission.
      vec3 orth=cross(beamDir,sun);
      float sheet=exp(-abs(dot(orth,v-origin))*6.);
      float axis=(q+b*t)*5.25;
      float lines=pow(.5+.5*cos(axis*6.283185),9.);
      float lengthwise=dot(sun,v-origin);
      float glint=pow(.5+.5*cos(lengthwise*4.4+seconds*2.2+floor(axis+.5)*17.),7.);
      float leak=exp(-depth);
      float beam=lines*sheet*(.52+1.26*glint)*leak;
      float density=k*8.5;
      float vapour=(.044+.07*sheet)*vis*(1.-k);
      tau=ds*(density+vapour);
      c=mix(vec3(.05,.061,.14),cyan*.59,vis);
      c+=(ivory*.59+gold*.85)*leak*k;
      result+=T*ds*(gold+.28*ivory)*beam*3.14;
    }
    float a=T*(1.-exp(-tau));
    result+=a*c;T-=a;
    t+=ds;
  }
  vec3 color=result+labBackground()*T;
  if(cut&&crossing>=0.){
    vec3 uv=coord(hitP);
    vec2 halfWidth=abs(uv.xy-.5);
    if(max(halfWidth.x,halfWidth.y)<.482){
      // The section is evaluated at the intersection, independent of step jitter.
      vec3 pos=advect(hitP);
      float d=textureLod(field,coord(pos),0.).r-.5;
      if(abs(d)<.38)d=boundary(pos,d,true);
      float rho=mask(d);
      float levels=.5+.5*cos(99.*d);
      float iso=pow(levels,5.);
      vec2 gr=abs(fract(hitP.xy*4.+.5)-.5);
      float grid=(1.-smoothstep(.015,.042,min(gr.x,gr.y)));
      float mark=step(.480,max(halfWidth.x,halfWidth.y));
      vec3 scan=gold*(.11*grid+.015+mark*.52);
      vec3 probe=mix(vec3(.51,.062,.024),gold+.43*ivory,smoothstep(.02,.48,d));
      float weight=rd.z>0.?1.:T;
      color+=weight*scan;
      color=mix(color,probe+iso*.32*ivory+grid*.11,min(.98,weight*(.17+.82*rho)*smoothstep(-.028,.034,d)));
      color+=weight*exp(-abs(d)*72.)*vec3(1.,.65,.27);
    }
  }
  return color;
}

// Compress the upper stops gently. Encode the history before quantization.
vec3 film(vec3 x){
  x*=exp2(exposure);
  vec3 v=x*(1.32*x+.159)/(x*(1.32*x+.95)+.224);
  return pow(max(v,vec3(0.)),vec3(.48));
}
void main(){
  vec2 uv=(2.*(gl_FragCoord.xy+subpixel)-resolution)/resolution.y;
  uv=mat2(cos(roll),sin(roll),-sin(roll),cos(roll))*uv;
  vec3 front=vec3(sin(angles.x),0.,cos(angles.x));
  vec3 right=vec3(front.z,0.,-front.x);
  vec3 up=UP*cos(angles.y)-front*sin(angles.y);
  vec3 rd=normalize(front*cos(angles.y)+UP*sin(angles.y)+tan(fov*.5)*(uv.x*right+uv.y*up));
  float jitter=fract(52.982*fract(dot(gl_FragCoord.xy,vec2(.06711056,.00583715)))+sequence);
  float mu=clamp(dot(rd,sun),-1.,1.);
  vec3 air;
  vec3 bg=skyLight(rd,mu,air);
  float transmittance=0.;
  vec3 color;
  float edgeX=gl_FragCoord.x-resolution.x*reveal;
  if(diagnostic>=5&&edgeX<0.){
    color=labBackground();
  }else if(diagnostic>0&&diagnostic<4&&edgeX<0.){
    color=inspectVolume(rd,jitter);
  }else{
    vec3 rad=integrate(rd,mu,jitter,bg,air,transmittance);
    vec2 edge=gl_FragCoord.xy/resolution-.5;
    color=film(rad*(1.-.47*dot(edge,edge)));
  }
  if(diagnostic>0&&reveal>0.&&reveal<1.&&abs(edgeX)<1.)color=vec3(1.);
  vec4 old=textureLod(history,gl_FragCoord.xy/resolution,0.);
  frag=mix(vec4(color,transmittance),old,blend)+vec4(vec3((jitter-.5)/255.),0.);
}
`
export const finish = `
precision highp float;
uniform highp sampler2D imageTex;
uniform vec2 resolution;
uniform float filtering;
uniform vec2 emitter;
uniform vec3 shaft;
out vec4 frag;
vec3 denoise(vec2 uv,vec3 center){
  // Range-weighted neighbours reduce the dither during single-sample motion.
  vec3 sum=center;
  float total=1.;
  for(int y=-1;y<=1;y++)for(int x=-1;x<=1;x++){
    if(x==0&&y==0)continue;
    vec3 next=textureLod(imageTex,uv+vec2(x,y)/resolution,0.).rgb;
    vec3 delta=next-center;
    float w=1./(1.+dot(delta,delta)*17.);
    sum+=w*next;
    total+=w;
  }
  return sum/total;
}
// Supplement the 3D haze integral with higher-frequency shafts at openings.
// Use actual camera transmittance, never the brightness of a sunlit surface.
vec3 lightShafts(vec2 uv,float noise){
  vec2 ray=emitter-uv;
  float r=length(ray*vec2(resolution.x/resolution.y,1.));
  if(shaft.r<=.0||r>.96)return vec3(0.);
  float stop=min(.99,.41/max(r,.001));
  float flux=0.;
  float lod=clamp(log2(resolution.y*.0018),.0,3.);
  for(int i=0;i<22;i++){
    float t=(float(i)+noise)/22.;
    vec2 p=uv+ray*(t*stop);
    float aperture=textureLod(imageTex,p,lod).a;
    float base=textureLod(imageTex,p,lod+4.).a;
    flux+=max(0.,aperture-.83*base)*(.4+t);
  }
  return shaft*(flux/22.)*exp(-4.6*r)*(1.-smoothstep(.68,.96,r));
}
void main(){
  vec2 uv=gl_FragCoord.xy/resolution;
  vec3 image=textureLod(imageTex,uv,0.).rgb;
  vec3 soft=textureLod(imageTex,uv,1.35).rgb;
  vec3 bloom=textureLod(imageTex,uv,3.).rgb*.64+textureLod(imageTex,uv,5.).rgb*.36;
  float grain=fract(52.982*fract(dot(gl_FragCoord.yx,vec2(.06711056,.00583715))))-.5;
  vec3 glow=max(bloom-.57,0.)*.21;
  if(filtering>0.)image=mix(image,denoise(uv,image),filtering);
  vec3 beams=lightShafts(uv,grain+.5);
  frag=vec4(image+.33*(1.-filtering)*(image-soft)+(glow+beams)*(1.-image)+grain*.009,1.);
}`
// Seed 18 cumulus ellipsoids from engine/forms.mjs, before voxelization.
// x, y, z, radius X/Y/Z, smooth union width in km
export const lobes:f64[]=[
  0,0.48,0.05,2.9,0.63,1.63,0.095,
  0.20098277740180492,0.3595562000386417,-0.7835391806448937,1.122932220662106,0.571077485086862,0.81053754273355,0.095,
  0.2968171249330044,0.37648335029371083,0.02214039191115949,0.8436560419362271,0.5185819627699675,0.6089547370366751,0.095,
  -0.18249541115015747,0.5835399935673923,-1.1104112668727875,1.0479967550480274,0.5569918712496291,0.7564487855985761,0.095,
  1.2056664814800024,0.3510616488847882,-0.032206331353422595,1.2626973438830813,0.5973491247900529,0.911420639193803,0.095,
  1.6386422030255199,0.37559267941862345,0.9350449845558071,0.7191976029536222,0.49518751935218464,0.5191200743123889,0.095,
  0.6575850070640445,0.5461553193908185,-0.7831720309656923,0.6758240657875781,0.48703459883225153,0.4878128595158458,0.095,
  -1.3850346307083965,0.586110236858949,-0.25806160762169605,0.7701319178383332,0.504761638691416,0.5558846925750375,0.095,
  -1.6108812166750432,0.48921959080733357,0.8129130346745826,1.2194727482185468,0.5892242007929599,0.880220931044966,0.095,
  2.4466064216941596,0.4652436149865389,0.6975354190116406,0.8190385030454259,0.5139546058356064,0.5911856864087284,0.095,
  -2.474560782685876,0.47237740630283953,0.4841199852181132,0.9325895937096561,0.5352987958100857,0.6731473759107292,0.095,
  -0.6185461017116904,0.5832751153316349,0.9496915732350673,0.764713900298439,0.5037432143418118,0.5519739430725574,0.095,
  -2.411549233272672,0.4325252175424248,0.2705532670601637,1.3202151817402106,0.608160748447408,0.9529372740380466,0.095,
  -1.6205815063789488,0.514374679075554,-0.8931719451643024,0.6807546632443322,0.48796140286547596,0.4913717870034277,0.095,
  -1.2476439014822245,0.42270562713034454,0.5165488420732869,0.5778189545825357,0.468612585447845,0.417072328119725,0.095,
  -1.834973962828517,0.5251011970452965,-0.5652809507384129,1.2963519287678416,0.6036751745804213,0.9357126703888178,0.095,
  2.9644283293560147,0.5743551269173622,-0.13927216438110376,1.124564996028878,0.571384397749789,0.81171608735919,0.095,
  3.115410315021873,0.5765913868602366,0.047035823053788665,1.0055655584379333,0.5490160824131454,0.7258217564664781,0.095,
  2.850092092752457,0.3318537768907845,-0.698072004521641,0.795775323314569,0.5095818276907085,0.5743942183323205,0.095,
  1.3442264735698701,0.5573101390525699,1.0110984481812486,1.0836021494578805,0.5636846145597519,0.7821489199094475,0.095,
  2.803353872448206,0.475752120623365,0.45601200754860455,0.7344644196507056,0.4980572217388544,0.530139731477201,0.095,
  -1.1082205555960536,0.42260214225389064,-1.1448000090719244,0.6512901465224336,0.48242295987263784,0.4701041659109294,0.095,
  2.39216527171433,0.5271705967746675,-0.13108312262200694,0.7118963215290337,0.49381509803177326,0.5138499764420092,0.095,
  -2.6113807981833816,0.5399509997479618,0.441000232891652,1.1295360827872996,0.5723188125540036,0.815304240207374,0.095,
  -2.3684961410664025,0.7765059029543772,-0.10591638255864383,0.7963366145058068,0.6524203588722274,0.7963366145058068,0.095,
  -1.7045377251304519,0.7131691767083554,0.17833148546531025,0.1693251370936878,0.15300963948624807,0.1780733207428738,0.063,
  -3.0519945979949727,0.8623919484596744,-0.40199382419639695,0.18684802855941038,0.16891504445418026,0.19804429432072,0.063,
  -2.7824028641303724,1.0704493627781675,-0.42505720359966775,0.41701415597936703,0.45563274235649837,0.4350225345490203,0.063,
  -2.6895704623841814,1.2849060889684338,-0.1873529562940907,0.18776981490755829,0.23545457327631275,0.17121808894282944,0.063,
  -2.215408815603204,0.6903662283773406,0.48926324953238626,0.3596353384802134,0.3503365936726525,0.35318844838082475,0.063,
  -2.5464605660404724,1.222979848921432,0.3587481189367107,0.19446197661738532,0.24028273355118313,0.19224655717343733,0.063,
  -1.7973560863621496,0.7819327124601616,0.0447793983685493,0.32362137609692965,0.33992549625744195,0.2813182503658229,0.063,
  -1.8772832163964148,1.125037338875442,-0.23311500248629644,0.39880371501272216,0.4389925605075466,0.4497817226857939,0.063,
  -2.788855277836534,0.9615616935141973,-0.41945086225313977,0.37292814292121157,0.46996366311258236,0.3822943366442187,0.063,
  -2.384776224023884,0.702842315498446,-0.7713492551482608,0.3431098421970209,0.33818236217253805,0.3447944099159168,0.063,
  -2.153870347496928,0.7726031162907261,-0.8094876047650044,0.3308253034814933,0.4044632595393425,0.3406718416910068,0.063,
  -2.4574188617310924,1.1508644222770128,-0.5916336211756457,0.2873022681633342,0.22881615389504054,0.3065846742890587,0.063,
  -2.4774655923520226,0.5631537950677397,0.6789800871978575,0.18872969042427287,0.17039449356238964,0.20257702478723902,0.063,
  -2.1929853394714187,1.3431485163943844,0.5008585852757096,0.9520596885805716,0.9408589863619766,0.9968624974549515,0.095,
  -2.484495572049863,2.0646639071686037,0.9642501151063789,0.23560740882634376,0.2569549463604842,0.20584349873606184,0.063,
  -1.87332224692629,1.0824116658263658,-0.1965457582463126,0.2969956384663043,0.3314091595091665,0.25263789900302547,0.063,
  -2.892988513830139,1.137283311431084,0.4389508275231515,0.3637913632418426,0.39712495244775275,0.3238945935951176,0.063,
  -2.771546440053672,1.4514986868331965,-0.13934765418159334,0.4716373317483338,0.6025409782673046,0.488953723470327,0.063,
  -1.6010253437475717,1.3207707106134872,0.8074344575545552,0.4379076426421598,0.5527734032932766,0.3793128170681253,0.063,
  -1.5675591296375804,1.2597769007500923,0.6505411168381764,0.4622317898665853,0.5554163088726928,0.44475244598425434,0.063,
  -1.6868923467916712,1.8501776587784917,0.47763264202053707,0.48679619651395495,0.4649680619067139,0.45615993162456614,0.063,
  -2.811228504485267,1.3296531823677211,1.1386234088657203,0.4277505078731126,0.4004951277001582,0.43733950925194964,0.063,
  -2.362218599113606,1.4680450134819296,1.4415528358918763,0.27482977098359285,0.32157073423984955,0.2952880013431883,0.063,
  -2.3489868220647296,1.9338763509177443,-0.028972493183510584,0.28603884935371626,0.232686291981728,0.24859024439268737,0.063,
  -2.0227108454619023,1.3086409622568531,-0.21745047509747528,0.4114790716754328,0.3887014250188794,0.40125334093344683,0.063,
  -1.5922200855777668,1.4300259258310477,1.0729771108510051,0.28175904230525345,0.2839585071023828,0.2370352946837394,0.063,
  -1.4917318680008873,1.229115116438642,-0.7350979172252119,0.7131844197937054,0.8335921789796558,0.7687572317256824,0.095,
  -1.720670497852499,1.9530038010054178,-1.060258313067917,0.16092527373268647,0.13736824257767738,0.179220209037506,0.063,
  -0.9181310950263181,0.9791637284123575,-0.6421659870677965,0.2533112524198995,0.2658312121318017,0.2567181642910845,0.063,
  -1.8780361135896273,1.8469486734218752,-0.8391911140670765,0.14881129335228518,0.11613239530571148,0.16317126074803917,0.063,
  -1.6835771799987411,1.560098861787012,-0.26361776332728276,0.24162389991978128,0.21432303502069613,0.23156743123236528,0.063,
  -1.1633778078386792,1.8375194434068087,-0.5611763935775467,0.35655864143048294,0.43901413386563715,0.3457831303295766,0.063,
  -1.5483464386857986,1.7358964379342336,-0.224527390239871,0.22380979532800116,0.23273976036957844,0.2451447532169259,0.063,
  -2.086411496797061,0.9722732266558303,-0.8741347160100984,0.27293912269518533,0.26741009773080704,0.29804280012501777,0.063,
  -1.5699044054818325,1.5585667907435936,-0.14554516003819018,0.2174783212944163,0.25455203258232767,0.21841690868804456,0.063,
  -1.4727303970690115,1.6240018024541278,-1.2936252655600695,0.15690256092053728,0.19186387265385174,0.1615696203516259,0.063,
  -1.160842249301507,1.441763536028526,-0.1731224705889911,0.266391137962115,0.2862998968534664,0.2289802404113873,0.063,
  -1.3208057961969617,0.9847251603480565,0.019955461083353332,0.1499883623587051,0.12476905403466547,0.13347307865365052,0.063,
  -1.0404720391886995,1.0631083375605015,-1.076090750655145,0.3604670009004815,0.29640087619852656,0.3401476100433061,0.063,
  -1.1773964789292977,0.8187008481172217,-1.3383148409503267,0.2029290922993848,0.20351983095855172,0.20873725737281856,0.063,
  -0.9493098171598279,2.028697684576921,0.1318874286673963,1.0614188110975549,1.3359236760365776,1.0522686489329207,0.095,
  -1.5984411767401103,1.5615412095351062,0.229200431466828,0.46731832666641976,0.5979148403484005,0.4672613528538601,0.063,
  -0.033507450663806004,2.606674177244064,-0.2736662239379456,0.22135890366105238,0.20612444358153395,0.24892338841991873,0.063,
  -0.6750876715131537,2.9575086051443202,-0.4821149025596604,0.32104934026490656,0.3791909412759486,0.29276058380500386,0.063,
  -1.1396067874427929,2.919435405227648,-0.4524082825909531,0.3657640837395067,0.4585767905741735,0.38808952332188573,0.063,
  -0.6051871312760674,2.43534268683276,-0.8517743430433661,0.257628009747338,0.3151174299353543,0.2919689163362194,0.063,
  -0.03810673767668726,2.2158773398090594,0.5903442023237889,0.3567331449279093,0.38286227318736904,0.3575930931376291,0.063,
  -1.0420210013986277,1.8498310748917826,1.1090035649261925,0.3325091069263078,0.3830980035827664,0.2806262527395044,0.063,
  -0.24210151200576513,2.248656558540107,-0.3954585352856336,0.2747856672504439,0.2961095130190529,0.2830472794202311,0.063,
  -0.030020535205637078,2.2180596183762957,-0.15014069390882875,0.3481513904019333,0.44230328265489366,0.36424370657880306,0.063,
  -0.9220411141467786,1.4856698378927007,-0.6548905605923203,0.3577402108440705,0.4143880860997029,0.3444203702112975,0.063,
  -0.5650776977897323,2.2769518332912564,-0.6531342916831089,0.3688647203324587,0.3114075274140395,0.35596137246482407,0.063,
  -0.7826684803200056,2.492727701222189,0.9706252916387746,0.5052496951840503,0.42068176926887263,0.4838995036226843,0.063,
  -1.4936579233065892,2.4198280860786117,0.977366822579369,0.20450814851379745,0.23923173613406226,0.18625185047429577,0.063,
  -1.2358413155788095,2.493905979635704,0.6950097317808228,0.5119190605163717,0.489113251535917,0.4374267289604014,0.063,
  -1.8647365022657212,2.356192645234613,-0.49668192437984626,0.21031380049965864,0.2614008456770434,0.19561636243893743,0.063,
  -0.1470019065105188,2.5161174437104545,0.15143248781266877,0.4264422467085542,0.5279128958764199,0.44668529465515927,0.063,
  -1.6400260803559519,1.8807428402608222,-0.4388839882939679,0.5362812501403806,0.5651091660443879,0.4549720282994039,0.063,
  -0.8676772390275101,1.8273444570998496,-0.7911584221982904,0.5234422312105068,0.5705772727422822,0.5287982578762708,0.063,
  0.012034483883101466,1.534739773648082,0.5095147127472403,0.2670806487730861,0.2188780675944568,0.22824639863673907,0.063,
  -0.7156413249205797,3.1732373151183126,0.08167489666491748,0.9277186795519664,1.0186714912727475,0.8822422736915759,0.095,
  -0.7324861894374725,2.837962599157208,-0.5930393720833034,0.41155394492150316,0.45299559301926196,0.42491332486976524,0.063,
  -0.9736146452710465,3.9026445124985174,-0.43230825757570324,0.2328826761776062,0.28730158605806644,0.20330549317791752,0.063,
  -1.544164623879813,3.1622686528514263,0.3393083384909461,0.3725329496811108,0.33826155852280493,0.3457281731669092,0.063,
  -0.4364311308744821,3.858721317780698,0.36944438183904293,0.3238073757438051,0.28573250616970186,0.34824700984860224,0.063,
  -1.1619951933750803,3.577092377968862,0.5346606368225567,0.3612538833529984,0.3247852420163003,0.3361885382507046,0.063,
  -0.8919722913288506,2.925171399282513,0.7463111776215776,0.32906192607614704,0.3564037995759539,0.3122170081366334,0.063,
  -1.350340257747216,3.454093174319877,0.2519043917840736,0.4779359181601433,0.4972480834907353,0.41628311523898504,0.063,
  -1.3691888577927411,3.549530903350686,0.13197841349156486,0.3418325818455859,0.303440851441615,0.2906651439001294,0.063,
  -1.3778027615330397,3.0756401872843884,0.351344391854995,0.39962862447747516,0.49759973818670955,0.45191065258055635,0.063,
  -0.008001879937294176,3.075933683195803,0.5090022136892307,0.44216134184159417,0.5336101381833803,0.41178230931363496,0.063,
  -0.7919382395578866,3.2568713251343415,0.8111156607868901,0.2974607597291121,0.24817146414175567,0.25010340097601264,0.063,
  -0.3587322952960634,3.655438548191916,0.5222226274782433,0.436723918387783,0.36945373455475183,0.48457216100987277,0.063,
  -1.3798595546894847,3.0597619433999124,0.7812764196918506,0.2003070776425464,0.25199480519219425,0.1978619269455066,0.063,
  -1.4328274087017523,3.7318405918980218,-0.1808889205956162,0.26984636486657054,0.23343377629456935,0.2971870482759386,0.063,
  -0.9288021028345044,3.8258759416693224,-0.35553348350585656,0.38845813824591496,0.3859933435734312,0.4070655466933858,0.063,
  -1.4488571243793054,3.305414724520174,0.03492271430675512,0.3694963397831801,0.344565858831309,0.40786959374718357,0.063,
  -0.881916608933056,3.9148369026149226,-0.19084661069572137,0.4301145818773997,0.3496666243764713,0.4355419338701774,0.063,
  -1.5834346246438966,3.0963593159390097,0.427422939876839,0.1859207503771744,0.20126285513053008,0.1917493862776332,0.063,
  0.11109262992953875,1.979909665138461,0.48728575445711614,1.194151596600446,1.4480263454840054,1.2599709759406281,0.095,
  -0.835751668832239,2.5590722595993447,0.1815917440328374,0.273620150963992,0.2998163455873528,0.2934231384238552,0.063,
  0.8327315947903512,1.908945421370983,-0.3451405576779419,0.41692610680812564,0.42520009098238204,0.38413048506855685,0.063,
  0.6644866710193735,2.811111612064064,0.9772293258140327,0.3645950178385626,0.4660064789429397,0.323052562677362,0.063,
  -0.6858820506443798,2.7750453765749192,0.014458466942671055,0.47242708437327746,0.5090957255079145,0.4753554617973374,0.063,
  -0.6748091771748529,1.3233884632335728,0.9986900715576663,0.3064652780567194,0.2675718272219908,0.3360903124539288,0.063,
  1.0996051731819096,1.733620984251763,0.7911474114037607,0.590535058762129,0.5233823495494645,0.5519701260382259,0.063,
  -0.15591010092866794,3.0165929113020487,1.0941168539963133,0.3206440654405012,0.3887219962782607,0.35213109190016767,0.063,
  0.7786487523830671,2.012630028616514,1.5206882126107357,0.28534146401582006,0.30973466389451726,0.2455740211177146,0.063,
  0.5838576018720281,2.7089720344773762,1.1847077012115037,0.5881467977779904,0.6879152943496809,0.49460513688150276,0.063,
  0.6175095174179815,2.178859271070057,1.5277777112776043,0.4982727485976583,0.495338278533743,0.5234704926784175,0.063,
  -0.30249954421081393,2.9788290773978874,0.6426057185145013,0.46705281140072075,0.3898659312636441,0.43306794713271646,0.063,
  -0.4902137015393001,2.6046059726089186,0.15142224360907575,0.5763638216435046,0.7120579078219599,0.5065777938705118,0.063,
  0.8060962478574644,2.417543077078841,-0.5142613579328461,0.35371897649194356,0.3107071916505786,0.3642318922002383,0.063,
  0.05824216132260862,2.3860469682807226,1.3418103002069472,0.5756713504973034,0.7160429203865853,0.5381723892601885,0.063,
  -0.8257911050932539,1.3035545344981596,0.9534178074733066,0.233954598331587,0.2260290811311425,0.2252274825184572,0.063,
  1.1928171674770307,2.275003941826492,0.18885648512710534,0.3566633957551141,0.34465221633099363,0.31764131511540195,0.063,
  0.9115637650459938,2.2702458179083096,0.055987672548640344,0.6057731183808661,0.7673981200061751,0.6687474938910623,0.063,
  0.002693493082005338,2.80058886903843,-0.15782163786694897,0.4666894865345863,0.3882270509979667,0.5024392619438249,0.063,
  0.56353772551734,2.898163600663468,0.5639340993668884,0.9511726932549384,1.0064734312348766,1.0838944644067903,0.095,
  -0.34667788257631404,2.86406356173242,0.7818373760541343,0.3390254543932328,0.3238939411880713,0.2917668974699187,0.063,
  1.3360271870238503,3.0416769865867974,0.2548093284099165,0.37059231548067684,0.30781077461654277,0.3799411241302829,0.063,
  1.3994642191927325,2.459640392259949,0.649300031011064,0.2697193434126048,0.33760339940291106,0.25223916236581734,0.063,
  0.3371077529137414,3.687514475616865,1.1338414199479505,0.35488003549272656,0.29387423706050053,0.400217197280845,0.063,
  -0.2809046668319114,2.9216281343300525,0.7541053717139597,0.23845968520804942,0.1987719877502958,0.20123067312220078,0.063,
  0.6985617664036429,3.593120379012045,0.2378985275971407,0.4884206295021038,0.5272989884106116,0.5183921226025175,0.063,
  0.4167533627843167,3.171170912144471,1.3419941441451178,0.47720917491354686,0.5275214475283838,0.501344543029636,0.063,
  0.9567205541094799,3.66744766018874,1.157031322070623,0.28803396408603743,0.36092385337871485,0.3023509311492995,0.063,
  0.19044372645191837,3.111207454148464,-0.2464679377177058,0.3165797853781824,0.24871313189398497,0.27520057185973085,0.063,
  1.2425345736464357,3.0698204551774606,0.3506595314594954,0.39893664835134957,0.4383263365190901,0.4541977452070972,0.063,
  0.41122479669219747,3.075356770661499,-0.19262416889853107,0.42548265547189584,0.4872948215430186,0.43199230904158514,0.063,
  -0.4097824606972954,2.6611294107713825,0.37227095501351243,0.23072079380298385,0.22275606345808144,0.2247615663555156,0.063,
  0.43998249904630266,3.2003730976419758,1.2998702388264622,0.37515898054094016,0.30165538016763993,0.40935519296809836,0.063,
  0.624064137955136,2.673422058824187,1.4151160953175799,0.4669200015276314,0.4016908171581968,0.4885801602996343,0.063,
  0.15478535323149534,3.107089613280415,-0.13994982715168303,0.47606367657041054,0.6016592252267331,0.5122586068995431,0.063,
  0.003940711697656668,1.3405482573691754,-0.7751785666402429,1.0970786220483248,1.2142423583835826,0.9479611394398146,0.095,
  -0.6033613319591911,1.6862721964989358,-1.2503132179058905,0.348204059101123,0.41646719762273465,0.3808090265404515,0.063,
  -0.27462731261562456,1.2909274942225766,-1.5907699353940166,0.4784014384077565,0.5374902280563286,0.44374621003013043,0.063,
  -0.7127705242430178,2.2515721697900943,-0.9461324770731326,0.2349653956589964,0.26192854703991103,0.23282322828506496,0.063,
  0.02593911528721861,1.5130709554722388,-1.5296171044982132,0.5797463738798889,0.7346622547266191,0.6174887813728932,0.063,
  0.3435496867064035,1.1595054677715537,0.0025517828527341635,0.3214834184671913,0.3208225718926707,0.2940836652308745,0.063,
  0.8605635169051368,1.3199281080707748,-0.7275824412589891,0.48834828325859825,0.6126942933726391,0.4504235480187395,0.063,
  0.1808504128873009,2.2279679361783944,-1.2251187112058786,0.3899605730558679,0.4751074597535114,0.35583450231808783,0.063,
  0.19141505112826163,1.5243947394024144,-1.4264243301626638,0.5149995178842697,0.5238301478918695,0.4612583262421757,0.063,
  -0.9743506623784391,1.085517923381146,-0.9501967544377293,0.4537908860853897,0.38454460649849376,0.5046804756706007,0.063,
  0.7124458817386117,0.9390015508121984,-1.4205939770255636,0.29155728008516757,0.30623616973115464,0.3229758227806917,0.063,
  -0.8039240074484669,0.8144435295514337,-0.5747033267769879,0.4533582913827665,0.5276097152474495,0.4148251865068424,0.063,
  0.8045015511577677,0.9902412425955823,-0.6460873518109627,0.4461307281704548,0.5169165840147402,0.38639140336477096,0.063,
  -0.590761617194764,1.8327518931610796,-1.2433705181229018,0.5581448224661265,0.5342099055418804,0.5980838531063817,0.063,
  0.7967725556461277,1.880815998040391,-0.6332255289440126,0.2815383597107649,0.28753749376884613,0.3020852162173203,0.063,
  -0.1745390929151019,1.3149426810168185,-0.03362310509289612,0.4856323856289071,0.4298144920224427,0.46013780058022646,0.063,
  0.6190580143389512,1.2510279537398745,-1.531981648129313,0.2711556323753772,0.2989002105430081,0.24123287497662932,0.063,
  -0.32498925276465074,2.146867725992937,-1.174175465755856,0.2937789063354948,0.32990515554409355,0.2497668283954302,0.063,
  1.321198768382892,1.5267149193724616,-0.3694431353826076,1.1942349569986574,1.2505667945929337,1.0815712818101046,0.095,
  2.1698843080696912,1.6327342044560704,-1.0177220664684563,0.4721610819785747,0.573229295280152,0.5087851446892361,0.063,
  0.9029683377350264,1.2312958765950195,-1.1586258422935543,0.4083659965038364,0.49518127101732123,0.4389019231508865,0.063,
  1.7478404881048113,2.259194662716016,-0.6841870899085808,0.49694758734457295,0.5371071331491551,0.4995320283005431,0.063,
  0.4360879587125547,1.377685312834293,-0.3993094363981274,0.5397882466904045,0.6014058657864204,0.5102777380666138,0.063,
  0.45751476619143805,1.6920721877140377,0.3393962085819779,0.3944614767707218,0.4295829741033042,0.42904828558320646,0.063,
  0.6980854255224308,2.0795893581527394,0.16161167358130185,0.6247078261098225,0.6060561822089368,0.5995629654272912,0.063,
  2.152651544994648,1.29216153813019,0.3381592976858638,0.23155911304424784,0.29328592549529053,0.21058355168840684,0.063,
  0.5706133788443697,1.8090644889885308,0.2121379647385248,0.48209060480048777,0.5836440219297194,0.41973271640339194,0.063,
  0.37980677507315597,1.576807014932492,-0.3990090823256152,0.5029552336032433,0.587485959846701,0.5040589194585107,0.063,
  2.1282322790148673,1.375287696804477,-0.3991512645224884,0.58988675767622,0.613035708601678,0.6688184733605413,0.063,
  2.131628458350154,2.130955675353474,-0.2271788296780084,0.3515791960816908,0.3291300155131118,0.3157418824973657,0.063,
  1.6569918257141822,2.4402911185585356,-0.6818436675500497,0.5998681595552213,0.5218253608807225,0.639209503369837,0.063,
  0.7101102319449141,2.647852693566218,-0.1950929811605375,0.2681552380114506,0.21160311179767474,0.30356973768986384,0.063,
  1.0691935057853579,0.9788035374683246,-1.152535467934138,0.41509818112403823,0.33963946730113104,0.43639157677075163,0.063,
  0.5143833520291778,1.9067221960984035,0.16566288699184956,0.5277985223070011,0.5515897868275661,0.5869203961392025,0.063,
  2.306119575777976,1.6728918079640163,-0.6453204241776869,0.39196545193401766,0.43343409880499933,0.4339004552176917,0.063,
  1.440060592649913,1.5907257745644394,-1.3638263378760471,0.5143296226858038,0.4600884638773239,0.5027909618795532,0.063,
  2.0178998982626943,1.1426498082466423,0.21193862673826513,0.7902311244638637,0.7992110236054984,0.6465527381977065,0.095,
  1.344291201120163,0.7887327195512368,0.10693645884359683,0.1534739755721248,0.18109666051822876,0.16203043725686997,0.063,
  2.5308960024007305,1.356355229087455,0.5508398443754878,0.29145473169250147,0.3503142392069883,0.2719324741327799,0.063,
  2.5698881464135477,0.8846901446531237,-0.04291192158552587,0.36603905516324936,0.3902379646419655,0.35437181924493644,0.063,
  1.4857568242853705,1.5251032880562754,0.08572403650672461,0.34251988649905885,0.42598469153700097,0.3357760921256231,0.063,
  1.5686915314106664,1.4455214274183392,0.3874828430210241,0.39992808935780916,0.32118828354944245,0.3965078221683375,0.063,
  2.47033387244749,0.8175395922269078,-0.04473885440638797,0.3851308558299873,0.4179912570740074,0.3617491851080959,0.063,
  2.3997427455772233,0.9413232554898951,0.7705223611045229,0.23094583652803283,0.19413656472006188,0.19725724452530227,0.063,
  2.294351428519193,1.6551929156097387,0.47347029266717844,0.20961384522055007,0.16685802500345223,0.18176512695502678,0.063,
  2.1136234131969567,1.6027941688464247,-0.14191717488631683,0.3865164204350952,0.3600613973551434,0.3375440157792205,0.063,
  2.502183060614741,1.4587540865076187,0.43813904035466333,0.4135353654097364,0.4266315652631213,0.391499296027432,0.063,
  2.650725512603728,1.346195935840148,0.3977940541896532,0.2670348800659207,0.2658038299050382,0.3003514773432608,0.063,
  2.575238078499947,1.0727271250614752,0.5151581992226523,0.2333855995110983,0.24201077179769645,0.19863476429858407,0.063,
  2.6454646466954337,0.8615543873190408,0.0017616700151108777,0.2703739525810641,0.23595906159612273,0.2937098453780311,0.063,
  1.6845736819360673,1.150388632133351,0.7258855497205393,0.16439913652489682,0.14937204826292566,0.16027996929522279,0.063,
  2.8134173151906583,0.7301372670801356,0.37044812947511674,0.6336920302964281,0.4906002815198153,0.5825878343047807,0.095,
  2.8777772963593917,0.8021413222122342,-0.17299808324175103,0.21833836564731715,0.19008308499980317,0.24265129898793117,0.063,
  3.2065661540393537,1.050398178312523,0.2264227707990651,0.1317641952364997,0.14910463055209638,0.11682079316077532,0.063,
  2.5226421928642,1.1337380594430646,0.38052170319403483,0.1801965681545465,0.20528844095948953,0.17817937149388208,0.063,
  3.235818975436149,0.7245217171182208,0.7359944636142197,0.1464653519707791,0.1325688139997615,0.1390804946546368,0.063,
  2.3139815737679226,0.6952505583277208,0.1073358749277224,0.25994709069802024,0.3151438932063482,0.22934442959834733,0.063,
  3.096084249178915,0.6382446440228235,0.05683773720527574,0.2720550555688772,0.32560660534695945,0.22916972423314086,0.063,
  2.9256413288224965,0.5412001578859579,0.8031236594025289,0.29394496174706075,0.35186671096021127,0.32894258640049423,0.063,
  2.8021024863677746,0.9942092067555373,-0.01834492510710939,0.3143834099792658,0.25899426805443315,0.32901009653968405,0.063,
  0.26683553257505593,0.37514690509997306,1.7762210790976836,0.3869745312468149,0.181878029686003,0.2708821718727704,0.095,
  3.964698315456035,0.7427260416932404,0.008371039195542995,0.49162085010902956,0.23106179955124387,0.34413459507632066,0.095,
  -3.328392311033963,0.568309156820178,-0.5096743685205406,0.3943477482325397,0.18534344166929365,0.2760434237627778,0.095,
  -1.2807162644397418,0.6929186090920121,-1.6930811093716827,0.47770821050740775,0.22452285893848162,0.3343957473551854,0.095,
  2.424608106612256,0.5905937055218965,1.5344657519060805,0.4278648168849759,0.20109646393593866,0.2995053718194831,0.095,
  3.627847961335567,0.1256920556537807,0.6770112127312221,0.19383545108605177,0.09110266201044433,0.13568481576023622,0.095,
  -1.8794990626293742,0.6353597148507834,1.7166618699273504,0.19523841470945627,0.09176205491344444,0.13666689029661938,0.095,
  -1.4215710428492763,0.48590423761866985,1.7271694871084988,0.28998851267155257,0.1362946009556297,0.20299195887008678,0.095,
  -2.926838683362287,0.17778166636824608,1.0219712514790802,0.3712567516160198,0.1744906732595293,0.25987972613121385,0.095,
  -3.5585455951450737,0.026650622515007855,-0.01563082123331752,0.19480477838311344,0.09155824584006331,0.1363633448681794,0.095,
  1.8590777698162682,0.7266633945889771,-1.4807155494118014,0.3377543182927184,0.15874452959757765,0.23642802280490285,0.095,
  1.3447971696703762,0.5869286560919136,1.7529684447907412,0.4723880812479183,0.22202239818652159,0.3306716568735428,0.095,
  3.2796799993354497,0.6113533361442387,-0.3566647378538792,0.5575630673347041,0.2620546416473109,0.39029414713429283,0.095,
  -2.0427640427583382,0.1147145435679704,1.465454153482269,0.18293579206569122,0.08597982227087486,0.12805505444598383,0.095,
  2.993684583009358,0.11371903985738754,0.8626871091599709,0.5645915071945637,0.26535800838144497,0.3952140550361946,0.095,
  3.900307699187925,0.33273168639279904,-0.6373161757834432,0.45309907837072383,0.2129565668342402,0.31716935485950665,0.095,
  3.106958698711135,0.49167046575807033,-0.14196122347720996,0.5541051273746416,0.26042940986608154,0.38787358916224907,0.095,
  2.8011331973862967,0.6596043703239411,1.2781251083570009,0.48667624486144634,0.22873783508487977,0.3406733714030124,0.095,
  0.18211272494195008,0.7203760530427098,-1.7604966900602377,0.32381081997416916,0.1521910853878595,0.2266675739819184,0.095,
  3.3857002451237683,0.6180488859117031,-1.0480802442819432,0.31287133404053746,0.1470495269990526,0.21900993382837622,0.095,
  -3.7485112528771576,0.06825196509249508,0.2856891166570432,0.3192437579017132,0.1500445662138052,0.22347063053119923,0.095,
  -2.070045490419358,0.37921064524911346,-1.7923077969336196,0.5081309678894468,0.23882155490803997,0.3556916775226127,0.095,
  -3.386356321869657,0.5198863089550286,-0.12716923355586063,0.21748545095790178,0.10221816195021383,0.15223981567053124,0.095,
  -3.012569692238081,0.0856954000890255,-0.8954762454236272,0.16722047842107712,0.07859362485790625,0.11705433489475398,0.095,
  -3.15338902203663,0.2916466432623565,0.6788298633050918,0.192316433833912,0.09038872390193864,0.1346215036837384,0.095,
  3.3424228472414477,0.6396048387419433,-0.9926687000987733,0.4910382371209562,0.2307879714468494,0.3437267659846693,0.095,
]
