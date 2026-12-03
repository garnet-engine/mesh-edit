#include <stdio.h>
#include <stdlib.h>
#include "mikktspace.h"
static int nf; static int *sizes; static int *offs; static float *data; static float *out;
static int getNumFaces(const SMikkTSpaceContext*c){return nf;}
static int getNumVerts(const SMikkTSpaceContext*c,int f){return sizes[f];}
static void getPos(const SMikkTSpaceContext*c,float p[],int f,int v){float*d=data+(offs[f]+v)*8;p[0]=d[0];p[1]=d[1];p[2]=d[2];}
static void getNorm(const SMikkTSpaceContext*c,float p[],int f,int v){float*d=data+(offs[f]+v)*8;p[0]=d[3];p[1]=d[4];p[2]=d[5];}
static void getTex(const SMikkTSpaceContext*c,float p[],int f,int v){float*d=data+(offs[f]+v)*8;p[0]=d[6];p[1]=d[7];}
static void setT(const SMikkTSpaceContext*c,const float t[],float s,int f,int v){float*o=out+(offs[f]+v)*4;o[0]=t[0];o[1]=t[1];o[2]=t[2];o[3]=s;}
int main(){ if(scanf("%d",&nf)!=1) return 1; sizes=malloc(sizeof(int)*nf); offs=malloc(sizeof(int)*nf); int tot=0;
 for(int i=0;i<nf;i++){scanf("%d",&sizes[i]); offs[i]=tot; tot+=sizes[i];}
 data=malloc(sizeof(float)*8*tot); out=calloc(4*tot,sizeof(float));
 for(int i=0;i<8*tot;i++){ scanf("%f",&data[i]); }
 SMikkTSpaceInterface it={0}; it.m_getNumFaces=getNumFaces; it.m_getNumVerticesOfFace=getNumVerts; it.m_getPosition=getPos; it.m_getNormal=getNorm; it.m_getTexCoord=getTex; it.m_setTSpaceBasic=setT;
 SMikkTSpaceContext ctx={&it,0}; genTangSpaceDefault(&ctx);
 for(int i=0;i<tot;i++) printf("%.9g %.9g %.9g %.9g\n",out[i*4],out[i*4+1],out[i*4+2],out[i*4+3]);
 return 0; }
