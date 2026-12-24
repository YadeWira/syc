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

/* real blocks: tokens (own table per 131072 sequences), offsets of 2 or 3 bytes, literals raw */
typedef struct { u8*tok,*off,*lit; int ntok,noff,nlit,out,nch; u32 (*tab)[256]; int*chtok; } B6;
static B6 enc[4096];
#define E(l,m,k) ((l)|(m)<<8|(k)<<16)     /* l 17 = extended, m 33 = extended; kind 0 near, 1 prev, 2 far */
static void ext(u8**p,int v){ while(v>=255){*(*p)++=255;v-=255;} *(*p)++=v; }
static void encode(D*d,B6*b){
  b->tok=malloc(d->n*3+d->out/200+4096); b->off=malloc(d->n*3+64); b->lit=d->lits; b->out=d->out;
  b->nch=(d->n+131071)/131072; b->tab=malloc(1024*(b->nch+1)); b->chtok=malloc(4*(b->nch+1)); u8*t=b->tok,*o=b->off; u32 rep=1; int L=0;
  for(int c=0;c<b->nch;c++){ int a=c*131072,z=a+131072<d->n?a+131072:d->n; static __thread u32 cn[3][18][34]; static __thread short code[3][18][34];
    memset(cn,0,sizeof cn); u32 r2=rep;
    for(int i=a;i<z;i++){Q q=d->q[i]; int k=q.off==r2?1:q.off>65536?2:0; r2=q.off; cn[k][q.lit>16?17:q.lit][q.len>32?33:q.len]++;}
    for(int round=0;round<2;round++){ int n=0; u32*T=b->tab[c]; memset(code,0xff,sizeof code);
      #define ADD(l,m,k) do{code[k][l][m]=n;T[n++]=E(l,m,k);}while(0)
      for(int l=1;l<=17;l++)ADD(l,0,1); for(int k=0;k<3;k++)ADD(0,33,k);
      while(n<256){ u32 best=0;int bl=0,bm=0,bk=0; for(int k=0;k<3;k++)for(int l=0;l<18;l++)for(int m=1;m<34;m++) if(code[k][l][m]<0&&cn[k][l][m]>best){best=cn[k][l][m];bl=l;bm=m;bk=k;}
        if(!best)break; ADD(bl,bm,bk); }
      while(n<256)T[n++]=E(0,33,1);
      if(!round)for(int k=0;k<3;k++)for(int l=1;l<18;l++)for(int m=1;m<33;m++)if(code[k][l][m]<0)cn[k][0][m]+=cn[k][l][m]; }
    u8*t0=t;
    for(int i=a;i<z;i++){Q q=d->q[i]; int k=q.off==rep?1:q.off>65536?2:0; rep=q.off; int l=q.lit>16?17:q.lit,m=q.len>32?33:q.len; int base=k==1?2:4;
      int x=code[k][l][m]; if(x>=0){*t++=x; if(l==17)ext(&t,q.lit-0); if(m==33)ext(&t,q.len-base);}
      else { if(l){*t++=code[1][l][0]; if(l==17)ext(&t,q.lit);} x=code[k][0][m]; if(x>=0){*t++=x;if(m==33)ext(&t,q.len-base);} else {*t++=code[k][0][33];ext(&t,q.len-base);} }
      if(k!=1){ u32 v=q.off-1; memcpy(o,&v,4); o+=k?3:2; } L+=q.lit; }
    b->chtok[c]=t-t0; }
  b->ntok=t-b->tok;b->noff=o-b->off;b->nlit=L+d->tail; }
static inline __attribute__((always_inline)) int dec6(B6*b,u8*o,int far){ u8*o0=o; const u8*l=b->lit,*t=b->tok,*f=b->off; u64 prev=1;
  u8*oend=o+b->out-64; const u8*fend=b->off+b->noff,*lend=b->lit+b->nlit;
  /* entry: lit 0-7, ml 8-15, bits 16-23 offset bytes, 24 prev, 25 slow */
  for(int c=0;c<b->nch;c++){ u32 T[256]; for(int i=0;i<256;i++){u32 e=b->tab[c][i];int k=e>>16,x=e&255,m=e>>8&255; T[i]=x|m<<8|(k==1?0:k==2?3:2)<<16|(k==1)<<24|(u32)(x==17||m==33)<<25;}
    const u8*te=t+b->chtok[c];
    while(t<te){ u32 e=T[*t++]; u32 v; u64 lit=e&255,ml=e>>8&255; 
      if(__builtin_expect(e>>25&1,0)){ if(lit==17){lit=0;int y;do{y=*t++;lit+=y;}while(y==255);} if(ml==33){ml=e>>24&1?2:4;int y;do{y=*t++;ml+=y;}while(y==255);} }
      if(__builtin_expect(o+lit+ml>oend||l+lit>lend||f+(e>>16&3)>fend,0)){ memcpy(o,l,lit);o+=lit;l+=lit; if(!(e>>24&1)){v=0;memcpy(&v,f,e>>16&3);f+=e>>16&3;prev=v+1ull;} if(ml&&prev>(u64)(o-o0))return -1; for(u64 k=0;k<ml;k++)o[k]=o[k-prev]; o+=ml; continue; }
      _mm_storeu_si128((void*)o,_mm_loadu_si128((void*)l)); if(__builtin_expect(lit>16,0))memcpy(o+16,l+16,lit-16); o+=lit;l+=lit;
      memcpy(&v,f,4); u64 nd; if(far){ v=_bzhi_u32(v,(e>>16&3)*8); f+=e>>16&3; } else { v&=0xffff; f+=e>>16&2; } nd=v+1ull; 
      __asm__("testl %2,%1; cmovz %3,%0":"+r"(prev):"r"(e),"i"(1<<24),"r"(nd):"cc");
      if(__builtin_expect(prev>(u64)(o-o0),0))return -1; const u8*m=o-prev;
      if(__builtin_expect(prev>=32,1)){ _mm256_storeu_si256((void*)o,_mm256_loadu_si256((void*)m)); if(__builtin_expect(ml>32,0))for(u64 k=32;k<ml;k+=32)_mm256_storeu_si256((void*)(o+k),_mm256_loadu_si256((void*)(m+k))); }
      else if(prev>=16){for(u64 k=0;k<ml;k+=16)_mm_storeu_si128((void*)(o+k),_mm_loadu_si128((void*)(m+k)));} else for(u64 k=0;k<ml;k++)o[k]=m[k];
      o+=ml; } }
  int tail=b->lit+b->nlit-l; memcpy(o,l,tail); return o+tail-o0; }
static __attribute__((noinline)) int decN(B6*b,u8*o){return dec6(b,o,0);} static __attribute__((noinline)) int decF(B6*b,u8*o){return dec6(b,o,1);}
int main(int c,char**v){ FILE*f=fopen(v[1],"rb"); fseek(f,0,2); long n=ftell(f); rewind(f); u8*s=malloc(n+16); if(fread(s,1,n,f)!=n)return 1;
  long B=1l<<atoi(v[2]); int nb=(n+B-1)/B; R t={0}; double t0=omp_get_wtime(); if(c>8)pen=atof(v[8]);
  #pragma omp parallel for schedule(dynamic,1) num_threads(atoi(v[6]))
  for(int b=0;b<nb;b++){ long o=b*B; R r=block(dec+b,s+o,n-o<B?n-o:B,atoi(v[3]),atoi(v[4]),atoi(v[5]),atoi(v[7]));
    #pragma omp critical
    { u64*x=(u64*)&t,*y=(u64*)&r; for(int i=0;i<7;i++)x[i]+=y[i]; } }
  if(c>8)pen=pen; double bt=1e9,bn=1e9; u64 real=0; { u8*out=malloc(B+4096); memset(out,0,B+4096); for(int b=0;b<nb;b++){encode(dec+b,enc+b); real+=enc[b].ntok+enc[b].noff+enc[b].nlit+24+enc[b].nch*300;}
    int nf=t.far==0; for(int k=0;k<9;k++){ double q0=now(); for(int b=0;b<nb;b++)decF(enc+b,out); double q=now()-q0; if(q<bt)bt=q; if(nf){q0=now(); for(int b=0;b<nb;b++)decN(enc+b,out); q=now()-q0; if(q<bn)bn=q;} }
    for(int b=0;b<nb;b++){ int r=decF(enc+b,out); if(r!=enc[b].out||memcmp(out,s+b*B,r))printf("BAD %d %d %d\n",b,r,enc[b].out);} if(nf)printf("  sin marca lejana: %.0f MB/s\n",n/1e6/bn); printf("  bytes reales sin entropia: %.3f%%\n",100.0*real/n); }
  u64 T=t.tok+t.offb+t.litb; printf("%-14s B%s W%s ec%s mf%s %10lu %6.3f%%  tok %.1f off %.1f lit %.1f MB far %.1f%% rep %.1f%% pen %s seqs %.1fM dec %.0f MB/s\n",strrchr(v[1],'/')?strrchr(v[1],'/')+1:v[1],v[2],v[3],v[4],v[7],T,100.0*T/n,t.tok/1e6,t.offb/1e6,t.litb/1e6,100.0*t.far/(t.far+t.near_+t.rep),100.0*t.rep/(t.far+t.near_+t.rep),c>8?v[8]:"0",(t.far+t.near_+t.rep)/1e6,n/1e6/bt); }
