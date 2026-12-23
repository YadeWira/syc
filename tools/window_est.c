/* Size estimate of a v4/v5-like block with a bigger window: near offsets 2 bytes,
   far ones 3 (a flag in the token's table entry). Optimal forward parse, bt4.
   est FILE BLOCK_LOG WINDOW_LOG EC DEPTH THREADS MINFAR */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <math.h>
#include <omp.h>
typedef uint8_t u8; typedef uint32_t u32; typedef uint64_t u64;
typedef struct { float c; u32 off, len, dist, rep, lits; } N; /* len 1,dist 0 = literal */
static u32 rd(const u8*p){u32 x;memcpy(&x,p,4);return x;}
static double extc(int over){ return over<0?0:8.0*(1+over/255); }
static double pen=0; typedef struct{u32 lit,len,off;}Q; typedef struct{Q*q;int n;u8*lits;int tail,out;}D; static D dec[4096];
typedef struct { u64 tok,offb,litb,far,near_,rep,miss; } R;
static R block(D*dd,const u8*s,int n,int wlog,int ec,int depth,int minfar){
  int W=1<<wlog, HL=18; u32 M=W-1; R r={0};
  u32*h=malloc(4u<<HL),*son=malloc(8ull*W); N*a=malloc(sizeof(N)*(n+1));
  double lc[256]; int*path=malloc(4ull*(n+1));
  /* literals' cost: first guess from the block, then from the parse's literals */
  double cnt[256]; for(int i=0;i<256;i++)cnt[i]=1; for(int i=0;i<n;i++)cnt[s[i]]++;
  int passes=ec?2:1;
  for(int pass=0;pass<passes;pass++){
    double t=0; for(int i=0;i<256;i++)t+=cnt[i];
    for(int i=0;i<256;i++){ double b=-log2(cnt[i]/t); lc[i]=ec?(b<1?1:b>11?11:b):8; }
    memset(h,0xff,4u<<HL); for(int i=0;i<=n;i++)a[i].c=1e30f;
    a[0].c=0;a[0].rep=1;a[0].lits=0; int skip=0;
    for(int i=0;i<n;i++){
      int cl[64]; u32 cd[64]; int nc=0;
      if(i+12<=n){ /* bt4 insert + find */
        u32 hh=(rd(s+i)*2654435761u)>>(32-HL); u32 cur=h[hh]; h[hh]=i;
        u32*p0=son+2*(i&M)+1,*p1=son+2*(i&M); int l0=0,l1=0,best=3,d=depth; int lim=n-i<256?n-i:256;
        for(;;){ if(cur==0xffffffffu||i-cur>=(u32)W||d--==0){*p0=*p1=0xffffffffu;break;}
          u32*pr=son+2*(cur&M); int l=l0<l1?l0:l1; const u8*q=s+cur;
          while(l<lim&&q[l]==s[i+l])l++;
          if(l>best){best=l; if(nc<64){cl[nc]=l;cd[nc++]=i-cur;}}
          if(l==lim){*p1=pr[0];*p0=pr[1];break;}
          if(q[l]<s[i+l]){*p1=cur;p1=pr+1;cur=*p1;l1=l;}else{*p0=cur;p0=pr;cur=*p0;l0=l;} } }
      if(skip>0){skip--;continue;}
      N*x=a+i; if(x->c>=1e29)continue;
      { float c=x->c+lc[s[i]]; u32 L=x->lits+1; if(L==17)c+=8; else if(L>17&&(L%255)==0)c+=8;
        if(c<a[i+1].c){a[i+1]=(N){c,0,1,0,x->rep,L};} }
      double base=x->c+8; int big=0;
      { u32 d=x->rep; if(d<=(u32)i&&i+2<=n){ int l=0; while(i+l<n&&s[i+l]==s[i+l-d])l++;
          int k0=l>=256?l:2;
          for(int k=k0;k<=l;k++){ float c=base+(k>32?extc(k-2):0); if(c<a[i+k].c)a[i+k]=(N){c,0,k,d,d,0}; }
          if(l>=256)big=l; } }
      if(nc&&!big&&cl[nc-1]>=256){ int l=cl[nc-1]; u32 d=cd[nc-1]; while(i+l<n&&s[i+l]==s[i+l-d])l++;
          float c=base+(d>65536?24+pen:16)+extc(l-4); if(c<a[i+l].c)a[i+l]=(N){c,0,l,d,d,0}; big=l; }
      if(!big){ int k=4; for(int j=0;j<nc;j++){ u32 d=cd[j]; int f=d>65536; if(f&&k<minfar)k=minfar;
          for(;k<=cl[j];k++){ float c=base+(f?24+pen:16)+(k>32?extc(k-4):0); if(c<a[i+k].c)a[i+k]=(N){c,0,k,d,d,0}; } } }
      else skip=big-1;
    }
    /* back, then count */
    int m=0; for(int i=n;i>0;){path[m++]=i;i-=a[i].len;}
    for(int i=0;i<256;i++)cnt[i]=0.01; r=(R){0};
    static __thread u32 tab[4][20][36]; memset(tab,0,sizeof tab); int lits=0,seqs=0; u32 rep=1; u64 lt=0;
    #define FLUSH do{ /* 232 commonest pairs one byte, the others one more */ \
      u32 v[4*20*36]; int q=0; for(int A=0;A<4;A++)for(int B=0;B<20;B++)for(int C=0;C<36;C++)if(tab[A][B][C])v[q++]=tab[A][B][C]; \
      int cmp(const void*x,const void*y){u32 a=*(u32*)x,b=*(u32*)y;return a<b?1:a>b?-1:0;} qsort(v,q,4,cmp); \
      for(int z=232;z<q;z++)r.miss+=v[z]; memset(tab,0,sizeof tab); seqs=0; }while(0)
    if(dd->q){free(dd->q);free(dd->lits);} dd->q=malloc(sizeof(Q)*(m+1)); dd->lits=malloc(n+64); dd->n=0; dd->out=n;
    while(m--){ N*x=a+path[m]; if(x->dist==0){dd->lits[lt]=s[path[m]-1];cnt[s[path[m]-1]]++;lits++;lt++;continue;}
      int isrep=x->dist==rep; int f=x->dist>65536; rep=x->dist; r.tok++; dd->q[dd->n++]=(Q){lits,x->len,x->dist}; 
      if(isrep)r.rep++; else if(f){r.far++;r.offb+=3;}else{r.near_++;r.offb+=2;}
      if(lits>16)r.tok+=1+lits/255; if(x->len>32)r.tok+=1+(x->len-(isrep?2:4))/255;
      tab[isrep?1:f?2:0][lits>16?17:lits][x->len>32?33:x->len]++; lits=0; if(++seqs==131072)FLUSH; }
    dd->tail=lits; FLUSH; r.tok+=r.miss;
    if(ec){ double t2=0,b=0; for(int i=0;i<256;i++)t2+=cnt[i]; for(int i=0;i<256;i++)b-=cnt[i]*log2(cnt[i]/t2); r.litb=b/8+144*(lt/65536+1); for(int i=0;i<256;i++)cnt[i]+=1; }
    else r.litb=lt;
  }
  free(h);free(son);free(a);free(path); return r; }
#include <immintrin.h>
#include <time.h>
static double now(){struct timespec t;clock_gettime(CLOCK_THREAD_CPUTIME_ID,&t);return t.tv_sec+t.tv_nsec*1e-9;}
static int run(D*d,u8*o){ u8*o0=o; const u8*l=d->lits; for(int i=0;i<d->n;i++){ Q q=d->q[i];
   _mm_storeu_si128((void*)o,_mm_loadu_si128((void*)l)); if(__builtin_expect(q.lit>16,0))memcpy(o+16,l+16,q.lit-16); o+=q.lit;l+=q.lit;
   const u8*m=o-q.off; if(__builtin_expect(q.off>=32,1)){ for(int k=0;k<q.len;k+=32)_mm256_storeu_si256((void*)(o+k),_mm256_loadu_si256((void*)(m+k))); }
   else if(q.off>=16){for(int k=0;k<q.len;k+=16)_mm_storeu_si128((void*)(o+k),_mm_loadu_si128((void*)(m+k)));} else for(int k=0;k<q.len;k++)o[k]=m[k];
   o+=q.len; } memcpy(o,l,d->tail); return o+d->tail-o0; }
int main(int c,char**v){ FILE*f=fopen(v[1],"rb"); fseek(f,0,2); long n=ftell(f); rewind(f); u8*s=malloc(n+16); if(fread(s,1,n,f)!=n)return 1;
  long B=1l<<atoi(v[2]); int nb=(n+B-1)/B; R t={0}; double t0=omp_get_wtime(); if(c>8)pen=atof(v[8]);
  #pragma omp parallel for schedule(dynamic,1) num_threads(atoi(v[6]))
  for(int b=0;b<nb;b++){ long o=b*B; R r=block(dec+b,s+o,n-o<B?n-o:B,atoi(v[3]),atoi(v[4]),atoi(v[5]),atoi(v[7]));
    #pragma omp critical
    { u64*x=(u64*)&t,*y=(u64*)&r; for(int i=0;i<7;i++)x[i]+=y[i]; } }
  if(c>8)pen=pen; double bt=1e9; { u8*out=malloc(B+4096); memset(out,0,B+4096); for(int k=0;k<7;k++){ double q0=now(); for(int b=0;b<nb;b++)run(dec+b,out); double q=now()-q0; if(q<bt)bt=q; }
    for(int b=0;b<nb;b++){ if(run(dec+b,out)!=dec[b].out||memcmp(out,s+b*B,dec[b].out))printf("BAD DECODE %d\n",b);} }
  u64 T=t.tok+t.offb+t.litb; printf("%-14s B%s W%s ec%s mf%s %10lu %6.3f%%  tok %.1f off %.1f lit %.1f MB far %.1f%% rep %.1f%% pen %s seqs %.1fM dec %.0f MB/s\n",strrchr(v[1],'/')?strrchr(v[1],'/')+1:v[1],v[2],v[3],v[4],v[7],T,100.0*T/n,t.tok/1e6,t.offb/1e6,t.litb/1e6,100.0*t.far/(t.far+t.near_+t.rep),100.0*t.rep/(t.far+t.near_+t.rep),c>8?v[8]:"0",(t.far+t.near_+t.rep)/1e6,n/1e6/bt); }
