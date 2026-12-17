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
// Cloud Lab formations and lighting from engine/library.mjs.
export const families: f64[][] = [
  [11.6, 7.5, 11.6, 2, 0.17, 1.94, 0, 9.27, 0.035, 40.5, 36],
  [21, 14, 17, 5, -0.35, 5.18, 0, 20, 0.025, 40, 24],
  [24, 9, 17, 3, 0, 2.86, 0, 13.1, 0.25, 42, 2.25],
  [16, 8, 12, 2, 0, 2.12, 0, 11.5, 0.16, 36, 19],
  [21, 9, 21, 2.2, 0, 2.13, -1.97, 6.45, 0.48, 59, 19],
  [21, 6, 21, 1.1, 0, 1.25, 0, 7.6, -0.39, 51, 20],
  [23, 12, 21, 3.3, 0, 3.85, 0, 17.1, 0.079, 42, 27],
  [24, 7, 24, 1.3, 0, 1.94, 0, 6.9, -0.17, 50, 21],
]
export const lamps: f64[][] = [
  [
    73, 38, 0.006, 0.062, 0.215, 0.52, 0.89, 1.32, 0.076, 0.22, 0.47, 2.68, 2.53, 2.32, 0.32, 0.52,
    0.83, 0.13, 0.16, 0.23, 0.62, 0.32,
  ],
  [
    -11, 12.4, 0.008, 0.029, 0.082, 0.17, 0.26, 0.38, 0.042, 0.076, 0.135, 2.44, 2.43, 2.36, 0.29, 0.4,
    0.6, 0.072, 0.092, 0.14, 0.77, 1.06,
  ],
  [
    -54, 7, 0.049, 0.135, 0.38, 1.35, 0.77, 0.62, 0.167, 0.137, 0.29, 3.45, 1.49, 0.93, 0.62, 0.52,
    0.91, 0.21, 0.147, 0.24, 0.86, 0.67,
  ],
  [
    56, 13, 0.009, 0.061, 0.185, 0.96, 0.69, 0.49, 0.047, 0.121, 0.248, 4.84, 2.27, 0.89, 0.24, 0.37,
    0.65, 0.089, 0.105, 0.152, 1.04, 0.92,
  ],
  [
    -19, 2, 0.012, 0.015, 0.056, 1.17, 0.228, 0.071, 0.061, 0.024, 0.064, 5.85, 1.04, 0.25, 0.255,
    0.153, 0.34, 0.112, 0.039, 0.056, 1.15, 1.14,
  ],
  [
    32, 9, 0.01, 0.025, 0.041, 0.257, 0.334, 0.34, 0.022, 0.051, 0.077, 1.71, 1.64, 1.29, 0.11, 0.19,
    0.26, 0.056, 0.076, 0.1, 1.32, 0.745,
  ],
  [
    21, 11.5, 0.002, 0.004, 0.016, 0.037, 0.08, 0.16, 0.003, 0.009, 0.034, 0.292, 0.51, 0.84, 0.047,
    0.093, 0.2, 0.011, 0.021, 0.041, 0.78, 0.52,
  ],
]
export const names: string[] = [
  "Cumulus",
  "Cumulonimbus",
  "Cirrus",
  "Lenticular",
  "Mammatus",
  "Stratocumulus",
  "Supercell",
  "Sea of clouds",
]
export const lights: string[] = [
  "High altitude",
  "Silver lining",
  "Pastel dawn",
  "Golden hour",
  "Afterglow",
  "Storm light",
  "Moonlight",
]
// 12 camera keys per family from examples/camera.mjs, sampled at the spline knots.
export const paths: f64[][] = [
  [
    0.17, 1.6156162378178034, -9.26432270459274, 0, 0.035, 40.5, -0.24999999999999997, 1.52, -5.76,
    0.14, 0.022050000000000004, 48, -0.11000000000000001, 2.45, -3.45, 0.38, 0.0176, 56, 0.36, 1.97,
    -1.26, 0.53, 0.08, 65, 0.75, 2.25, 0.34, -0.48, 0.155, 66, 2.2199999999999998, 2.61, 1.67, -2.04,
    -0.095, 61, 3.71, 3.04, 4.7, -2.47, -0.16, 54, 0.9800000000000001, 3.74, 7.3, -3.01, -0.29, 49,
    -4.63, 4.779999999999999, 5.84, -3.83, -0.39, 51, -7.7700000000000005, 4.49, 0.07, -4.71, -0.31, 47,
    -6.61, 3.08, -4.85, -5.32, -0.13, 45, -3.5700000000000003, 1.64, -8, -5.84, 0.028350000000000004,
    43,
  ],
  [
    -0.35, 4.680052081705753, -19.993750325514053, 0, 0.025, 40, 0.8, 5, -11, 0.12, 0.035, 48, 1.72,
    5.38, -6, 0.19, 0.17, 56, 2.34, 5.1, -2.8, 0.48, 0.21, 65, 2.66, 5.6, 0.19, -0.79, 0.18, 66, 3.88,
    6.03, 3.1, -2.13, 0.11, 61, 7.287540453074434, 7.553247033441208, 10.140237324703344, -2.47, -0.16,
    54, 1.3975728155339806, 9.063495145631068, 15.749730312837109, -3.01, -0.29, 49, -10.70598705501618,
    11.307292340884572, 12.599784250269687, -3.83, -0.39, 51, -17.48052858683927, 10.681618122977346,
    0.15102481121898598, -4.71, -0.31, 47, -14.977831715210357, 7.639546925566343, -10.463861920172599,
    -5.32, -0.13, 45, -8.419039913700107, 4.532750809061488, -17.25997842502697, -5.84,
    0.020250000000000004, 43,
  ],
  [
    0, -0.3809918662342504, -12.692752724409445, 0, 0.25, 42, -0.5935275080906148, 2.266472491909385,
    -8.139805825242718, 0.14, 0.1575, 48, -0.3956850053937433, 3.580711974110032, -4.875404530744337,
    0.38, 0.0176, 56, 0.2685005393743258, 2.9023948220064724, -1.7805825242718445, 0.53, 0.08, 65,
    0.8196332254584681, 3.2980798274002154, 0.48047464940668827, -0.48, 0.155, 66, 2.89697950377562,
    3.8068176914778853, 2.3599784250269686, -2.04, -0.095, 61, 5.002588996763754, 4.414476806903991,
    6.64185544768069, -2.47, -0.16, 54, 1.1446601941747574, 5.403689320388349, 10.316073354908305,
    -3.01, -0.29, 49, -6.783171521035598, 6.8733764832793955, 8.252858683926645, -3.83, -0.39, 51,
    -11.220496224379719, 6.463559870550162, 0.09892125134843582, -4.71, -0.31, 47, -9.581229773462782,
    4.471003236245954, -6.853829557713052, -5.32, -0.13, 45, -5.285221143473571, 2.436051779935275,
    -11.305285868392664, -5.84, 0.2025, 43,
  ],
  [
    0, 0.28784062393617127, -11.35311375881971, 0, 0.16, 36, -0.34, 2.61, -7.6, 0.17, 0.04, 48, 0.32,
    2.08, -4.6, 0.24, 0.08, 56, 0.76, 2.18, -1.95, 0.33, 0.045, 65, 1.19, 2.2, -0.03, -0.57, 0.015, 66,
    2.95, 2.55, 1.97, -2.08, 0.1, 61, 4.3915857605178, 3.484617044228695, 5.830636461704423, -2.47,
    -0.16, 54, 1.004854368932039, 4.353009708737865, 9.056094929881338, -3.01, -0.29, 49,
    -5.9546925566343045, 5.6431930960086305, 7.24487594390507, -3.83, -0.39, 51, -9.850053937432579,
    5.283430420711975, 0.08683926645091695, -4.71, -0.31, 47, -8.411003236245955, 3.5342394822006473,
    -6.016720604099245, -5.32, -0.13, 45, -4.639697950377562, 1.747831715210356, -9.924487594390508,
    -5.84, 0.12960000000000002, 43,
  ],
  [
    0, -0.8484756822425648, -7.691117251926383, 0, 0.48, 59, -0.55, -0.75, -6.86, 0.2, 0.47, 48, -0.12,
    0.11, -4.61, 0.48, 0.38, 56, 0.4, 0.77, -2.94, 0.51, 0.32, 65, 0.68, 0.51, -1.16, -0.29, 0.29, 66,
    1.85, 0.14, 1.34, -1.92, 0.34, 61, 2.59, -0.12, 3.5, -2.51, 0.38, 54, 0.5635922330097088,
    1.1030097087378639, 3.1092880258899678, -3.01, 0.23779999999999996, 49, -3.3398058252427187,
    0.5096375404530742, 2.0934304207119743, -3.83, 0.3198, 51, -5.524595469255664, 0.6750970873786408,
    -1.921294498381877, -4.71, 0.2542, 47, -4.717475728155341, 1.4795728155339805, -5.344595469255664,
    -5.32, 0.1066, 45, -2.602265372168285, 2.301165048543689, -7.536343042071198, -5.84,
    0.38880000000000003, 43,
  ],
  [
    0, 4.139431954936027, -7.0293088549155796, 0, -0.39, 51, 0.09, 3.17, -5.35, 0.14, -0.31, 48, 0.4,
    2.24, -3.76, 0.38, -0.17, 56, 0.15577130528586838, 1.6745954692556633, -1.033009708737864, 0.53,
    -0.24, 65, 0.4755124056094929, 1.445697950377562, 0.27874865156418555, -0.48, -0.16499999999999998,
    66, 1.6806903991370008, 1.6729600862998921, 1.369147788565264, -2.04, -0.07315, 61,
    2.9022653721682845, 1.9444120819848976, 3.8532901833872706, -2.47, -0.1232, 54, 0.6640776699029126,
    2.3863106796116504, 5.984897518878101, -3.01, -0.2233, 49, -3.9352750809061483, 3.042845738942826,
    4.7879180151024805, -3.83, -0.3003, 51, -6.509600862998921, 2.8597734627831715, 0.05738942826321467,
    -4.71, -0.2387, 47, -5.558576051779935, 1.969663430420712, -3.9762675296655874, -5.32,
    -0.10010000000000001, 45, -3.066235167206041, 1.0606148867313916, -6.558791801510248, -5.84,
    -0.3159, 43,
  ],
  [
    0, 2.5005047227346138, -17.04666719616003, 0, 0.079, 42, 0.2, 1.06, -11.4, 0.06, 0.19, 48, 1.5,
    0.38, -7.36, 0.16, 0.24, 56, 2.13, 0.58, -3.91, 0.37, 0.26, 65, 2.82, 1.1, -1.59, -0.72, 0.22, 66,
    3.81, 1.68, 2.29, -2.16, 0.21, 61, 6.530097087378642, 5.879126213592233, 8.66990291262136, -2.47,
    -0.16, 54, 1.4941747572815538, 7.170388349514564, 13.46601941747573, -3.01, -0.29, 49,
    -8.854368932038836, 9.088834951456311, 10.772815533980584, -3.83, -0.39, 51, -14.646601941747576,
    8.553883495145632, 0.12912621359223303, -4.71, -0.31, 47, -12.506796116504857, 5.952912621359223,
    -8.946601941747574, -5.32, -0.13, 45, -6.899029126213594, 3.2966019417475727, -14.75728155339806,
    -5.84, 0.06399, 43,
  ],
  [
    0, 3.107358208562273, -6.800534891675969, 0, -0.17, 50, 0.19, 3.22, -5.02, 0.17, -0.17, 48, 0.29,
    2.69, -3.26, 0.21, -0.11, 56, 0.14142394822006474, 2.3623300970873786, -0.937864077669903, 0.53,
    -0.24, 65, 0.43171521035598703, 2.117673139158576, 0.253074433656958, -0.48, -0.16499999999999998,
    66, 1.5258899676375404, 2.3240032362459546, 1.243042071197411, -2.04, -0.07315, 61,
    2.63495145631068, 2.570453074433657, 3.4983818770226542, -2.47, -0.1232, 54, 0.6029126213592234,
    2.9716504854368933, 5.433656957928803, -3.01, -0.2233, 49, -3.5728155339805827, 3.567715210355987,
    4.346925566343042, -3.83, -0.3003, 51, -5.910032362459548, 3.401504854368932, 0.05210355987055017,
    -4.71, -0.2387, 47, -5.046601941747573, 2.5933786407766988, -3.6100323624595467, -5.32,
    -0.10010000000000001, 45, -2.7838187702265373, 1.7680582524271844, -5.9546925566343045, -5.84,
    -0.13770000000000002, 43,
  ],
]

// Seeded ellipsoid recipes ported from engine/forms.mjs.
export const lobes: f64[] = []
export const offset = new Float64Array(3)
let state: u32 = 0
function rand(): f64 {
  state += 0x6d2b79f5
  let v: u32 = (state ^ (state >>> 15)) * (1 | state)
  v ^= v + (v ^ (v >>> 7)) * (61 | v)
  return f64(v ^ (v >>> 14)) / 4294967296
}
function jitter(amount: f64): f64 {
  return (2 * rand() - 1) * amount
}
function puff(x: f64, y: f64, z: f64, rx: f64, ry: f64, rz: f64, k: f64 = 0.095): void {
  lobes.push(x)
  lobes.push(y)
  lobes.push(z)
  lobes.push(rx)
  lobes.push(ry)
  lobes.push(rz)
  lobes.push(k)
}
export function generate(kind: i32, seed: u32): void {
  state = seed
  lobes.length = 0
  for (let i = 0; i < 3; i++) offset[i] = rand()
  switch (kind) {
    case 0:
      cumulus()
      break
    case 1:
      cumulonimbus()
      break
    case 2:
      cirrus()
      break
    case 3:
      lenticular()
      break
    case 4:
      mammatus()
      break
    case 5:
      stratocumulus()
      break
    case 6:
      supercell()
      break
    case 7:
      sea()
      break
  }
}
function cumulus(): void {
  const tilt = jitter(0.17)
  const crown = jitter(0.42)
  function head(x: f64, y: f64, z: f64, r: f64, h: f64, d: f64, n: i32): void {
    puff(x, y, z, r, h, d)
    for (let i = 0; i < n; i++) {
      const a = rand() * Math.PI * 2,
        v = rand() * 1.44 - 0.52,
        u = Math.sqrt(1 - v * v)
      const size = 0.19 + rand() * 0.34
      const spread = 1 - size * 0.67 + rand() * 0.23
      const b = r * size
      puff(
        x + r * spread * u * Math.cos(a),
        y + h * v * spread,
        z + d * u * Math.sin(a) * spread,
        b,
        b * (0.78 + rand() * 0.51),
        b * (0.84 + rand() * 0.3),
        0.063,
      )
    }
  }
  // Low horizontal shelf, then a series of updrafts of unequal age.
  puff(0, 0.48, 0.05, 2.9, 0.63, 1.63)
  for (let i = 0; i < 23; i++) {
    const x = jitter(3.12),
      r = 0.38 + rand() * 0.65
    const z = jitter(1.35) * Math.sqrt(1 - (x / 3.5) ** 2)
    puff(x, 0.32 + rand() * 0.28, z, r * 1.33, 0.36 + r * 0.25, r * 0.96)
  }
  const heads: f64[] = [
    -2.47, 0.84, 0.07, 0.83, 0.68, 0.83, 13, -1.84, 1.27, 0.35, 0.85, 0.84, 0.89, 12, -1.25, 1.18,
    -0.61, 0.77, 0.9, 0.83, 13, -0.72, 1.87, 0.11, 1.16, 1.46, 1.15, 19, -0.58, 3, 0.22, 1.02, 1.12,
    0.97, 18, 0.47, 1.85, 0.43, 1.27, 1.54, 1.34, 18, 0.75, 2.78, 0.53, 0.86, 0.91, 0.98, 15, 0.17,
    1.21, -1.03, 1.03, 1.14, 0.89, 17, 1.51, 1.5, -0.44, 1.06, 1.11, 0.96, 17, 2.3, 1, 0.3, 0.88, 0.89,
    0.72, 14, 3.1, 0.6, 0.25, 0.62, 0.48, 0.57, 8,
  ]
  for (let index = 0; index < heads.length; index += 7) {
    const x = heads[index],
      y = heads[index + 1],
      z = heads[index + 2],
      r = heads[index + 3],
      h = heads[index + 4],
      d = heads[index + 5],
      n = i32(heads[index + 6])
    const s = 1 + jitter(0.135)
    head(
      x + jitter(0.23) + tilt * y,
      y + jitter(0.15) + crown * Math.max(0, y - 1) * 0.5,
      z + jitter(0.26),
      r * s,
      h * s,
      d * s,
      n,
    )
  }
  for (let i = 0; i < 26; i++) {
    const a = rand() * Math.PI * 2
    const b = 0.16 + 0.43 * rand()
    puff(
      3.57 * Math.cos(a) + jitter(0.46),
      rand() * 0.76,
      1.92 * Math.sin(a) + jitter(0.32),
      b,
      0.47 * b,
      b * 0.7,
    )
  }
}
function cumulonimbus(): void {
  // Plumes overshoot the stable layer while the ice cap spreads downwind.
  const shear = 0.86 + jitter(0.58)
  puff(-0.72, 0.91, 0, 5.08, 1.19, 3.02)
  for (let i = 0; i < 34; i++) {
    const x = jitter(4.6),
      z = jitter(1.96)
    const h = 0.75 + rand() ** 2 * 3.57
    puff(x, 0.61 * h, z, 0.72 + rand(), 0.63 * h, 0.67 + rand())
  }
  for (let i = 0; i < 17; i++) {
    const a = i * 2.399,
      w = rand() * 2.37
    const x = -1.9 + w * Math.cos(a),
      z = w * Math.sin(a)
    const h = 8.69 - w * 0.84 + jitter(1.26)
    const r = 1.03 + jitter(0.34)
    puff(x + shear * 0.5, h * 0.51, z, r, h * 0.51, r)
    for (let j = 0; j < 14; j++) {
      const y = 1.06 + rand() * (h - 0.72),
        b = 0.46 + rand() * 0.69
      puff(x + shear * y * 0.137 + jitter(r), y, z + jitter(r), b, b * 1.21, b, 0.17)
    }
  }
  puff(0.67, 8.3, 0.49, 7.12, 1.07, 3.6, 0.2)
  for (let i = 0; i < 26; i++) {
    const x = jitter(5.86) + 0.78
    const r = rand() * 0.91 + 0.53
    puff(x, 8.26 + jitter(0.42), jitter(2.18), r * 2, r * 0.58, r, 0.14)
  }
  puff(-1.33, 9.03, -0.35, 2.3, 1.23, 1.74)
}
function cirrus(): void {
  // Guides get drawn out into ice fibres by the shear field in the shader.
  for (let i = 0; i < 17; i++) {
    const x = jitter(4.1),
      y = 3 + jitter(1.51),
      z = jitter(4.2)
    const l = 2.24 + rand() * 3.7
    puff(x, y, z, l, 0.27 + rand() * 0.24, 0.57 + rand() * 1.51)
    puff(x - l * 0.64, y - 0.04, z, l * 0.62, 0.24, 0.6)
  }
}
function lenticular(): void {
  const layers = 4 + Math.floor(2 * rand())
  const shift = jitter(0.62)
  for (let i = 0; i < layers; i++) {
    const t = f64(i) / (layers - 1)
    const r = 4.2 - t * 1.17 + 0.79 * Math.sin(t * 4.64) + jitter(0.31)
    const y = 1.02 + 2.41 * t
    const x = shift * (i - 1) + jitter(0.28)
    puff(x, y, jitter(0.24), r, 0.25 + (1 - t) * 0.16, r * 0.67)
    puff(x + 0.12, y - 0.12, jitter(0.15), r * 0.84, 0.21, r * 0.56)
  }
}
function mammatus(): void {
  puff(0, 4.23, 1.44, 8.82, 1.1, 7.42)
  // A suspended cellular canopy with pendant lobes of varying depth.
  for (let j = -3; j <= 6; j++)
    for (let i = -5; i <= 5; i++) {
      const x = 1.57 * (i + 0.5 * (j & 1)) + jitter(0.34)
      const z = j * 1.42 + jitter(0.39)
      if (Math.sqrt((x * 0.93) ** 2 + (z - 1.7) ** 2) > 7.95 + jitter(0.8)) continue
      const r = 0.7 + rand() * 0.4
      const h = 1.17 + rand() * 1.09 + 0.18 * Math.sin(i * 0.9 + j * 0.64)
      puff(x, 3.29 + jitter(0.23), z, r, h, r * 0.96, 0.14)
      if (rand() < 0.32) puff(x + 0.57, 3.18, z - 0.51, r * 0.58, h * 0.78, r * 0.52, 0.15)
    }
}
function stratocumulus(): void {
  // Rows of shallow cells alternate with clear slots.
  for (let i = -5; i <= 5; i++)
    for (let j = -6; j <= 6; j++) {
      if (rand() < 0.21) continue
      const x = i * 2.12 + jitter(0.73)
      const z = j * 1.86 + 0.48 * Math.sin(x * 0.92 + j * 0.8) + jitter(0.23)
      const r = 0.66 + rand() * 0.84
      puff(x, 0.83 + jitter(0.13), z, 1.36 * r, 0.54 * r, 0.75 * r, 0.14)
      puff(x - 0.63, 0.94 + jitter(0.24), z + 0.16, r, 0.47 * r, 0.57 * r)
    }
}
function supercell(): void {
  // A low wall cloud, flared mesocyclone and spiral bands of scud.
  puff(-0.53, 3.7, 0, 3.9, 3, 3.7)
  puff(0.24, 6.3, 0.34, 8.64, 1.45, 6.23)
  puff(-1.21, 1.23, -0.6, 2.07, 1.14, 1.86)
  for (let i = 0; i < 90; i++) {
    const a = i * 0.37,
      h = 0.5 + rand() * 5.32
    const w = 1.19 + h * 0.9 + jitter(0.43),
      b = 0.51 + rand() * 1.04
    puff(-1 + h * 0.22 + Math.cos(a) * w, h, Math.sin(a) * w * 0.83, b * 1.36, b * 0.53, b * 1.23, 0.12)
  }
  for (let i = 0; i < 22; i++) {
    const a = i * 0.22
    puff(
      -0.48 + 2.97 * Math.cos(a),
      1.15 + jitter(0.43),
      2.67 * Math.sin(a),
      0.77,
      0.46 + rand() * 0.51,
      0.81,
    )
  }
}
function sea(): void {
  // Long swell is computed in the shader. These towers breach its surface.
  for (let i = 0; i < 138; i++) {
    const x = jitter(12),
      z = jitter(12),
      r = 0.34 + rand() * 1.42
    const h = 0.52 + rand() ** 3 * 1.74
    puff(x, 1.05, z, r, h, r, 0.21)
    puff(x + 0.59, 1.08 + h * 0.35, z + 0.34, r * 0.61, h * 0.59, r * 0.6)
  }
}

// Construction views from Cloud Lab engine/samples.mjs.
export const pointVertex = `
  layout(location=0) in vec3 centre;
  layout(location=1) in vec3 radii;
  uniform vec3 eye;
  uniform vec2 angles,resolution;
  uniform float fov,roll,assembly,cutPlane;
  uniform int diagnostic;
  out vec4 ink;
  const float PI=3.14159265;
  void main(){
    vec3 f=vec3(sin(angles.x),0.,cos(angles.x));
    vec3 right=vec3(f.z,0.,-f.x);
    vec3 up=UP*cos(angles.y)-f*sin(angles.y);
    vec3 front=f*cos(angles.y)+UP*sin(angles.y);
    vec3 p;
    float size=1.;
    vec3 cold=vec3(.23,.72,1.),hot=vec3(1.,.39,.108);
    if(diagnostic==5){
      // Each instance is one actual ellipsoid, drawn as a family of rings.
      float band=float(gl_VertexID/160);
      float phi=2.*PI*float(gl_VertexID%160)/160.;
      float u=band<3.?0.:(band-8.)/6.;
      float r=sqrt(1.-u*u);
      vec3 a=vec3(r*cos(phi),u,r*sin(phi));
      if(band<1.)a=a.xzy;
      else if(band<2.)a=a.yxz;
      float j=float(gl_InstanceID);
      float lag=fract(j*.61803399);
      float growth=smoothstep(.68*lag,.68*lag+.32,assembly);
      p=centre+(centre-origin)*(.46*(1.-assembly))+a*radii*growth;
      float facing=max(0.,dot(normalize(eye-centre),a));
      float outline=pow(1.-abs(dot(normalize(eye-centre),a)),4.);
      vec3 col=mix(cold,vec3(.89,.97,1.),facing);
      if(growth<.998||mod(j,13.)<1.)col=mix(hot,vec3(1.,.9,.64),facing*.6);
      float k=band<3.?.78:.31;
      if(band==8.)k=0.;
      size=2.43;
      ink=vec4(col,growth*k*(.13+.66*facing+.35*outline)*smoothstep(.055,.31,max(radii.x,radii.y)));
      if(gl_VertexID==0){p=centre+(centre-origin)*(.46*(1.-assembly));size=4.8;ink=vec4(1.,.64,.23,growth*.96);}
    }else{
      ivec3 dim=textureSize(field,0);
      int j=gl_VertexID;
      ivec3 index=ivec3(j%dim.x,(j/dim.x)%dim.y,j/(dim.x*dim.y));
      vec3 uv=(vec3(index)+.5)/vec3(dim);
      vec2 voxel=texelFetch(field,index,0).rg;
      float d=voxel.r-.5;
      if(d<-.078||uv.z+0.003<cutPlane){
        gl_Position=vec4(2.,2.,2.,1.);gl_PointSize=1.;ink=vec4(0.);return;
      }
      vec4 l=textureLod(lighting,uv,0.);
      float shell=exp(-22.*abs(d));
      float edge=exp(-abs(uv.z-cutPlane)*78.);
      vec3 base=mix(cold,vec3(.95,.99,1.),l.g*.6+l.r*.36);
      p=world(uv);
      float fall=exp(-abs(uv.z-.39)*3.);
      size=3.5+1.75*edge+1.64*shell;
      vec3 c=mix(base,hot+vec3(.14,.08,0.),clamp(edge*2.+.16*l.b,0.,1.));
      ink=vec4(c,fall*(.15*voxel.g+.61*shell+.35*l.g*shell)+.73*edge);
    }
    vec3 delta=p-eye;
    float z=dot(delta,front);
    vec2 xy=vec2(dot(delta,right),dot(delta,up));
    xy=mat2(cos(roll),-sin(roll),sin(roll),cos(roll))*xy;
    gl_Position=vec4(xy*vec2(resolution.y/resolution.x,1.)/tan(fov*.5),0.,z);
    gl_PointSize=max(1.1,size*(resolution.y/935.)*clamp(span.x/max(.001,z),.68,1.7));
  }`
export const pointFragment = `
  precision highp float;
  in vec4 ink;
  uniform vec2 resolution;
  uniform float reveal;
  out vec4 color;
  void main(){
    if(gl_FragCoord.x>=reveal*resolution.x)discard;
    vec2 d=gl_PointCoord-.5;
    color=vec4(ink.rgb,ink.a*exp(-16.*dot(d,d)));
  }`

// GPU equivalent of the scalar noise functions in main.ts.
export const noiseShader = `
precision highp float;
precision highp int;
precision highp sampler3D;
uniform sampler3D randoms;
uniform vec3 texel;
uniform float slice;
layout(location=0) out vec4 a;
layout(location=1) out vec4 b;
layout(location=2) out vec4 c;
layout(location=3) out vec4 d;
float readFloat(int i) {
  uvec4 v=uvec4(round(texelFetch(randoms,ivec3(i%64,(i/64)%64,i/4096),0)*255.));
  return uintBitsToFloat(v.x|(v.y<<8)|(v.z<<16)|(v.w<<24));
}
int indexOf(ivec3 p,int n) {
  p=(p+ivec3(n))%n;
  return (p.z*n+p.y)*n+p.x;
}
float fieldAt(vec3 pos,int n,int base) {
  vec3 p=pos*float(n), t=smoothstep(vec3(0),vec3(1),fract(p));
  ivec3 origin=ivec3(p);
  float v=0.;
  for(int k=0;k<8;k++) {
    ivec3 off=ivec3(k&1,(k>>1)&1,k>>2);
    vec3 f=mix(1.-t,t,vec3(off));
    v+=f.x*f.y*f.z*readFloat(base+indexOf(origin+off,n));
  }
  return v;
}
float cellAt(vec3 pos,int n,int base) {
  vec3 p=pos*float(n);
  float r=1.;
  for(int z=-1;z<=1;z++) for(int y=-1;y<=1;y++) for(int x=-1;x<=1;x++) {
    ivec3 q=ivec3(p)+ivec3(x,y,z);
    int i=base+3*indexOf(q,n);
    vec3 delta=vec3(q)-p+vec3(readFloat(i),readFloat(i+1),readFloat(i+2));
    r=min(r,dot(delta,delta));
  }
  return 1.-sqrt(r);
}
vec4 noiseAt(float z) {
  vec3 pos=vec3(gl_FragCoord.xy,slice+z)*texel;
  return vec4(.58*fieldAt(pos,4,0)+.25*fieldAt(pos,8,64)+.12*fieldAt(pos,16,576)+.05*fieldAt(pos,32,4672),
              cellAt(pos,5,37440),cellAt(pos,11,37815),cellAt(pos,23,41808));
}
void main() {a=noiseAt(.5);b=noiseAt(1.5);c=noiseAt(2.5);d=noiseAt(3.5);}
`
