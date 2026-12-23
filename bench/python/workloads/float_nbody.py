import math
def run(n):
    b = [[0.0,0.0,0.0,0.0,0.0,0.0,39.47],[4.84,-1.16,-0.10,0.60,2.81,-0.02,0.037],[8.34,4.12,-0.40,-1.01,1.82,0.008,0.011],[12.89,-15.11,-0.22,1.08,0.86,-0.01,0.0017],[15.37,-25.91,0.17,0.97,0.59,-0.03,0.002]]
    dt = 0.01
    for _ in range(n):
        for i in range(5):
            bi = b[i]
            for j in range(i+1, 5):
                bj = b[j]
                dx = bi[0]-bj[0]; dy = bi[1]-bj[1]; dz = bi[2]-bj[2]
                d2 = dx*dx+dy*dy+dz*dz
                mag = dt / (d2 * math.sqrt(d2))
                bm = bj[6]*mag; cm = bi[6]*mag
                bi[3] -= dx*bm; bi[4] -= dy*bm; bi[5] -= dz*bm
                bj[3] += dx*cm; bj[4] += dy*cm; bj[5] += dz*cm
        for bi in b:
            bi[0] += dt*bi[3]; bi[1] += dt*bi[4]; bi[2] += dt*bi[5]
    return b[0][0]
print(round(run(60000), 6))
