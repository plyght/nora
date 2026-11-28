import sys, time
finish_key = sys.argv[1]; N = int(sys.argv[2]); spin=float(sys.argv[3]); zoom=float(sys.argv[4]); sy=float(sys.argv[5]); out=sys.argv[6]
sys.argv = ['x']
src = open('final.py').read()
src = src.split("sys.argv = ['x']\n", 1)[1].split("model = 'ceramic' if")[0]
exec(src)
model = 'ceramic' if finish_key.startswith('ceramic') else 'ring4'
t=time.time()
im = render_cam(model, finish_key, N, spin, zoom, (0.0, sy), (15, 15, 15))
im.resize((1024, 1024), Image.LANCZOS).save(out)
print(finish_key, round(time.time()-t), 's', flush=True)
