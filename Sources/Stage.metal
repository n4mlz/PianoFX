#include <metal_stdlib>
using namespace metal;

struct Globals {
    float4 base, top;
    float4 fx; // time, pixels/s, spark density, bloom
    float4 layout; // stage height, keyboard baseline, roll height, guide mode
};
struct Item { float4 key, timing; };
struct Vertex {
    float4 position [[position]];
    float2 p, local, halfSize;
    float4 data;
    float4 extra;
};

float hash(float x) {
    float3 p = fract(float3(x) * float3(.1031,.1030,.0973));
    p += dot(p, p.yzx+33.33);
    return fract((p.x+p.y)*p.z);
}
float2 corner(uint v) { return float2(v&1,v>>1); }
vertex Vertex sprite(uint v [[vertex_id]], uint i [[instance_id]], constant Globals &g [[buffer(0)]],
                     device const Item *items [[buffer(1)]], constant int &kind [[buffer(2)]]) {
    float line=g.layout.y;
    float2 canvas=float2(960,g.layout.x*.5);
    float2 uv=corner(v), center=canvas, r=center;
    float4 a=0, b=0;
    float rotation = 0;
    if (kind == 1) {
        float seed = i * 3.79;
        float t = g.fx.x;
        center = float2(hash(seed)*1920+14*sin(seed+t*.31),line+fract(hash(seed+3)+t*(.005+.012*hash(seed+4)))*g.layout.z);
        r = float2(1.4+3*hash(seed+1));
        a.x = (.03+.1*hash(seed+7))*(.65+.35*cos(t*1.7+seed));
    } else if (kind >= 2) {
        uint count = 160;
        Item item = items[kind==5 ? i/count : i];
        a=item.key; b=item.timing;
        if(kind==2){
            float height=a.z>0 ? line*.614 : line-3;
            r=float2(a.y,height)*.5;
            center=float2(a.x,line-r.y);
        } else if(kind==3) {
            float y0 = line + b.y*g.fx.y;
            float y1 = max(line+b.x*g.fx.y,y0+8);
            y1=min(g.layout.x+20.,y1);
            r=float2(a.y*.415+3, max(0.,y1-y0)*.5);
            center=float2(a.x,y0+r.y);
        } else if(kind==4) {
            center=float2(a.x,line+120);
            r=float2(160,194);
        } else {
            float idx=float(i%count), seed=fmod(b.w*203+idx,4093.);
            float f=a.w;
            float amount = g.fx.z*(.14+.86*f*f);
            float burst = hash(seed+.5);
            float age=b.x-.26*pow(burst,3.);
            float life=.36+hash(seed+1)*1.23;
            float fraction=age/life;
            if(idx>=amount*count || fraction<0 || fraction>=1){
                Vertex empty={}; empty.position=float4(2,2,0,1); return empty;
            }
            float drift = (hash(seed+2)-.5)*(50+180*f);
            float lift = (135+615*f)*(.26+.94*hash(seed+3));
            float sway = sin(4*age+seed);
            center = float2(a.x+(hash(seed+5)-.5)*a.y*.82+age*(drift+13*sway),
                            line+age*(lift-age*67)+3);
            float size=.84+3.1*pow(hash(seed+7),3.);
            r=float2(size*1.6,size*1.8+11*exp(-age*5)*f);
            rotation=atan2(drift+13*sway,max(50.,lift-134*age));
            b.z=pow(1-fraction,1.55)*(.5+f)*(.67+.33*cos(age*14+seed));
        }
    }
    float2 q=(2*uv-1)*r;
    float2 p=center+float2(q.x*cos(rotation)+q.y*sin(rotation),q.y*cos(rotation)-q.x*sin(rotation));
    return {float4(p/canvas-1,0,1),p,q,r,a,b};
}

float rounded(float2 q, float2 size, float radius) {
    float2 d=abs(q)-size+radius;
    return length(max(d,0.))+min(max(d.x,d.y),0.)-radius;
}
float3 palette(constant Globals &g, float y) {
    return mix(g.base.rgb,g.top.rgb,smoothstep(0.,g.layout.z*.94,y-g.layout.y));
}
fragment half4 paint(Vertex v [[stage_in]], constant Globals &g [[buffer(0)]], constant int &kind [[buffer(2)]]) {
    float2 p=v.p, q=v.local, r=v.halfSize;
    float4 a=v.data,b=v.extra;
    float y=p.y-g.layout.y, t=g.fx.x;
    float3 col=palette(g,p.y), rgb=0;
    if(kind==0) {
        float x=(p.x-960)/960.;
        float veil=.5+.5*sin(5*x+.001*y+.06*t+1.25*sin(x*6-.11*t+y*.002));
        float fog=exp(-abs(y)*.003)*(1-x*x*.68);
        rgb = float3(.0018,.0023,.005)+col*(.002+.025*fog*(.36+.65*veil));
        rgb += col*(.042*exp(-abs(y)*.12)+.36*exp(-abs(y)*1.2));
        rgb += (hash(p.x+1931.*p.y)-.5)*.0009;
        if (g.layout.w > 0.5) {
            // A0 and B0 precede C1. C and F fall at white-key offsets 2 and 5.
            float key=p.x*(52./1920.);
            float2 distance=abs(fract((key-float2(2,5))/7.+.5)-.5)*7.;
            float nearest=g.layout.w>1.5 ? min(distance.x,distance.y) : distance.x;
            float coverage=saturate(1.-nearest/fwidth(key));
            float fade=1.-.55*smoothstep(.55,1.,y/g.layout.z);
            if (y>0) rgb+=float3(.006,.007,.009)*coverage*fade;
        }
    } else if(kind==1) {
        rgb=col*a.x*exp(-5.*dot(q/r,q/r))*smoothstep(0.,90.,y);
    } else if(kind==2) {
        bool black=a.z>0;
        float d=rounded(q,r-float2(.95,.6),black?3.:2.);
        if(d>0.) discard_fragment();
        float h=.5+.5*q.y/r.y;
        float s=abs(q.x/r.x);
        if(black){
            float bevel=smoothstep(.64,.98,s);
            rgb=float3(.009,.012,.019)*(1.2-.8*h)+.014*bevel;
            rgb+=.063*exp(-abs(q.y+r.y-8.)*.79);
            rgb*=smoothstep(0.,.066,h)*.7+.3;
        } else {
            float lum=.48+.34*smoothstep(.19,.45,1.-h)-.24*h;
            lum*=.69+.31*smoothstep(0.,.13,1.-h);
            lum*=1.-.28*smoothstep(.81,1.,s);
            lum*=1.-.26*smoothstep(.45,.9,h)*smoothstep(.45,.9,s);
            lum*=.5+.5*smoothstep(.02,.045,h);
            rgb=float3(.91,.94,1)*lum;
        }
        rgb=mix(rgb,col*(.8+.85*h),saturate(a.w));
        rgb+=col*a.w*pow(h,4.)*2.4;
    } else if(kind==3) {
        float e=rounded(q,r-float2(2.7,1.6),min(5.,r.y*.55));
        float alpha=1.-smoothstep(-1.,.5,e);
        float rim=exp(-abs(e+1)*1.1);
        float shine=pow(saturate(.5-.5*q.x/r.x),4.);
        float grain=.065*sin(q.x*2.3+t+sin(y*.02+t));
        rgb=(col*(.44+.67*a.w+grain+1.5*shine)+(.34+col)*rim*.9)*alpha;
        rgb*=1.-smoothstep(.78,1.03,y/g.layout.z);
    } else if(kind==4) {
        float x=abs(q.x);
        float intensity=b.z;
        float flash=exp(-12.*b.x)*(.35+a.w);
        float blur=exp(-x*.023-abs(y)*.025);
        float beam=exp(-x*.095-abs(y)*.012)*smoothstep(-15.,5.,y);
        float ray=exp(-abs(y)*.49-x*.024);
        float wisp=sin(y*.028+t*2.+a.x)*6.;
        float filament=exp(-abs(q.x+wisp)*.22-abs(y)*.008)*smoothstep(0.,44.,y);
        rgb+=col*filament*.46*intensity;
        float core=exp(-length(float2(x*.066,y*.105)));
        rgb+=(col*(blur*.66+beam*.77+ray*.9)+(col+.7)*core*2.5)*intensity;
        rgb+=flash*(col+.68)*(ray*1.7+core*5.+beam);
        rgb*=1.-smoothstep(.72,1.,max(abs(q.x/r.x),abs(q.y/r.y)));
    } else {
        if(y<0.) discard_fragment();
        float z=dot(q/r,q/r);
        rgb=b.z*(col*(exp(-4.*z)*2.7)+float3(1,.95,.87)*exp(-15.*z)*2.);
    }
    return half4(half3(rgb),1);
}

struct Screen { float4 pos [[position]]; float2 uv; };
vertex Screen screen(uint v [[vertex_id]]) {
    float2 p=corner(v);
    return {float4(p*2.-1.,0.,1.),float2(p.x,1.-p.y)};
}
constexpr sampler linearClamp(filter::linear,address::clamp_to_edge);
fragment half4 extract(Screen v [[stage_in]],texture2d<half> scene [[texture(0)]]) {
    half3 c=scene.sample(linearClamp,v.uv).rgb;
    return half4(max(c-.59h,half3(0)),1);
}
fragment half4 finish(Screen v [[stage_in]],texture2d<half> scene [[texture(0)]],
                      texture2d<half> glow [[texture(1)]],constant Globals &g [[buffer(0)]]) {
    float3 c=float3(scene.sample(linearClamp,v.uv).rgb)+float3(glow.sample(linearClamp,v.uv).rgb)*g.fx.w*1.65;
    return half4(half3(1.-exp(-c*1.42)),1);
}
