"""
Fatcamp movement GIF rig  --  procedural mannequin + props + motion arrow, rendered with Eevee.

Run headless (see render.sh):
    Blender -b --factory-startup -P gifrig.py -- bench squat          # render these motion keys -> out/<key>.gif
    Blender -b --factory-startup -P gifrig.py -- --all                # every motions/*.json
    Blender -b --factory-startup -P gifrig.py -- --preview bench      # only frames 0/4/8 as PNGs, no GIF
    options: --keep-frames  --save-blend PATH  --out DIR  --frames N

Coordinate system (Blender, Z up, metres). The mannequin stands at the origin facing -Y, its LEFT side is +X.
Pelvis rotation is world Euler XYZ in degrees: +X pitch = lean forward, -90 = lying supine (head toward +Y),
+90 = lying prone (head toward -Y). Spine values are flexion degrees (+ = curl forward, - = arch).
Specs give LEFT-side targets; the right side is mirrored across X unless a *_r key is given.
"""
import bpy, bmesh, json, math, os, sys, time, subprocess, shutil, glob
from mathutils import Vector, Matrix, Euler, Quaternion
from bpy_extras.object_utils import world_to_camera_view

HERE = os.path.dirname(os.path.abspath(__file__))
MOTIONS = os.path.join(HERE, 'motions')
GIFTOOL = os.path.join(HERE, 'bin', 'giftool')

# ----------------------------------------------------------------------------- colours
def srgb(h, a=1.0):
    h = h.lstrip('#')
    c = [int(h[i:i + 2], 16) / 255 for i in (0, 2, 4)]
    return tuple((x / 12.92) if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4 for x in c) + (a,)

COL = dict(bg='#16161a', floorlit='#1d1d22', clay='#c4bcb1', joint='#a1998f', accent='#d4a194',
           arrow='#e8483a', steel='#a3a8b0', plate='#3a3d46', pad='#33343c', frame='#6a6e78',
           foam='#2a2b31', mat='#26272e', rubber='#3d7bd9')

# ----------------------------------------------------------------------------- tiny helpers
V = lambda *a: Vector(a[0] if len(a) == 1 else a)
rad = math.radians

def mirror_v(v):
    return [-v[0], v[1], v[2]]

def mirror_rot(r):
    return [r[0], -r[1], -r[2]]

def link(ob, coll=None):
    (coll or bpy.context.scene.collection).objects.link(ob)
    return ob

def mat_principled(name, col, rough=0.6, metal=0.0, spec=0.35, coat=0.0):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    b = m.node_tree.nodes['Principled BSDF']
    b.inputs['Base Color'].default_value = srgb(col)
    b.inputs['Roughness'].default_value = rough
    b.inputs['Metallic'].default_value = metal
    for k in ('Specular IOR Level', 'Specular'):
        if k in b.inputs:
            b.inputs[k].default_value = spec
    if coat and 'Coat Weight' in b.inputs:
        b.inputs['Coat Weight'].default_value = coat
    m.diffuse_color = srgb(col)
    return m

def mat_emit(name, col, strength=1.0):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    nt = m.node_tree
    nt.nodes.clear()
    e = nt.nodes.new('ShaderNodeEmission')
    e.inputs['Color'].default_value = srgb(col)
    e.inputs['Strength'].default_value = strength
    o = nt.nodes.new('ShaderNodeOutputMaterial')
    nt.links.new(e.outputs[0], o.inputs[0])
    return m

def finish_mesh(name, bm, mat, smooth=True, sharp_deg=None):
    if sharp_deg is not None:
        for e in bm.edges:
            if len(e.link_faces) == 2 and e.calc_face_angle(0) > math.radians(sharp_deg):
                e.smooth = False
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    me = bpy.data.meshes.new(name)
    bm.to_mesh(me)
    bm.free()
    if smooth:
        for p in me.polygons:
            p.use_smooth = True
    ob = bpy.data.objects.new(name, me)
    if mat:
        me.materials.append(mat)
    return link(ob)

# ----------------------------------------------------------------------------- primitive geometry
def capsule_prof(L, r0, r1, bulge=0.0, bpos=0.5, cap0=1.0, cap1=1.0, n=12, nc=7):
    """(t, r) samples along a tapered capsule of body length L; t is normalised by L (caps extend past 0..1)."""
    k = math.log(0.5) / math.log(min(max(bpos, 0.05), 0.95))
    pts = []
    for i in range(nc + 1):
        a = math.pi / 2 * i / nc
        pts.append((-r0 * cap0 * math.cos(a) / L, r0 * math.sin(a)))
    for i in range(1, n):
        s = i / n
        pts.append((s, r0 + (r1 - r0) * s + bulge * math.sin(math.pi * s ** k)))
    for i in range(nc, -1, -1):
        a = math.pi / 2 * i / nc
        pts.append((1 + r1 * cap1 * math.cos(a) / L, r1 * math.sin(a)))
    return pts

def lathe_bm(p0, p1, prof, side=(1, 0, 0), ra=1.0, rb=1.0, seg=28, bm=None, offset=(0, 0, 0)):
    p0, p1, off = V(p0), V(p1), V(offset)
    d = p1 - p0
    dn = d.normalized()
    s = V(side)
    A = (s - dn * s.dot(dn)).normalized()
    B = dn.cross(A)
    bm = bm or bmesh.new()
    rings = []
    for t, r in prof:
        c = p0 + d * t + off
        if r < 1e-6:
            rings.append([bm.verts.new(c)])
            continue
        rings.append([bm.verts.new(c + A * (math.cos(2 * math.pi * k / seg) * r * ra) +
                                   B * (math.sin(2 * math.pi * k / seg) * r * rb)) for k in range(seg)])
    for i in range(len(rings) - 1):
        r0, r1 = rings[i], rings[i + 1]
        if len(r0) == 1 and len(r1) == 1:
            continue
        for k in range(seg):
            k2 = (k + 1) % seg
            if len(r0) == 1:
                bm.faces.new((r0[0], r1[k2], r1[k]))
            elif len(r1) == 1:
                bm.faces.new((r0[k], r0[k2], r1[0]))
            else:
                bm.faces.new((r0[k], r0[k2], r1[k2], r1[k]))
    return bm

def sphere_bm(c, r, bm=None, scale=(1, 1, 1)):
    bm = bm or bmesh.new()
    res = bmesh.ops.create_uvsphere(bm, u_segments=28, v_segments=18, radius=r)
    for v in res['verts']:
        v.co = V(v.co.x * scale[0], v.co.y * scale[1], v.co.z * scale[2]) + V(c)
    return bm

def cyl_bm(p0, p1, r, seg=32, bm=None, bevel=0.0, r1=None):
    """Cylinder (or cone if r1 given) from p0 to p1."""
    bm2 = bmesh.new()
    p0, p1 = V(p0), V(p1)
    d = p1 - p0
    res = bmesh.ops.create_cone(bm2, cap_ends=True, segments=seg, radius1=r, radius2=r if r1 is None else r1,
                                depth=d.length)
    if bevel > 0:
        caps = [e for e in bm2.edges if abs(e.verts[0].co.z - e.verts[1].co.z) < 1e-6]
        bmesh.ops.bevel(bm2, geom=caps, offset=bevel, segments=2, affect='EDGES', profile=0.5)
    q = V(0, 0, 1).rotation_difference(d.normalized())
    M = Matrix.Translation((p0 + p1) / 2) @ q.to_matrix().to_4x4()
    bmesh.ops.transform(bm2, matrix=M, verts=bm2.verts)
    return merge_bm(bm, bm2)

def box_bm(c, size, bevel=0.01, bm=None, rot=None):
    bm2 = bmesh.new()
    bmesh.ops.create_cube(bm2, size=1.0)
    bmesh.ops.scale(bm2, vec=V(size), verts=bm2.verts)
    if bevel > 0:
        bmesh.ops.bevel(bm2, geom=list(bm2.edges), offset=bevel, segments=3, affect='EDGES', profile=0.5)
    M = Matrix.Translation(V(c))
    if rot:
        M = M @ Euler([rad(a) for a in rot]).to_matrix().to_4x4()
    bmesh.ops.transform(bm2, matrix=M, verts=bm2.verts)
    return merge_bm(bm, bm2)

def torus_bm(c, R, r, axis=(0, 1, 0), seg=32, rs=12, bm=None, arc=1.0):
    bm2 = bmesh.new()
    rings = []
    n = seg if arc >= 1 else seg + 1
    for i in range(n):
        a = 2 * math.pi * arc * i / seg
        ring = []
        for j in range(rs):
            b = 2 * math.pi * j / rs
            x = (R + r * math.cos(b)) * math.cos(a)
            z = (R + r * math.cos(b)) * math.sin(a)
            y = r * math.sin(b)
            ring.append(bm2.verts.new((x, y, z)))
        rings.append(ring)
    for i in range(seg if arc >= 1 else seg):
        ra_, rb_ = rings[i], rings[(i + 1) % n]
        for j in range(rs):
            bm2.faces.new((ra_[j], ra_[(j + 1) % rs], rb_[(j + 1) % rs], rb_[j]))
    q = V(0, 1, 0).rotation_difference(V(axis).normalized())
    bmesh.ops.transform(bm2, matrix=Matrix.Translation(V(c)) @ q.to_matrix().to_4x4(), verts=bm2.verts)
    return merge_bm(bm, bm2)

def merge_bm(dst, src):
    if dst is None:
        return src
    me = bpy.data.meshes.new('_tmp')
    src.to_mesh(me)
    src.free()
    dst.from_mesh(me)
    bpy.data.meshes.remove(me)
    return dst

# ----------------------------------------------------------------------------- mannequin
# Rest joint positions, LEFT side (+X). Height ~1.78 m.
J = dict(
    pelvis=(0, 0, 0.94), spine1=(0, 0, 1.04), spine2=(0, 0.005, 1.15), chest=(0, 0, 1.27),
    neck=(0, 0.012, 1.46), head=(0, 0.0, 1.565), head_top=(0, -0.005, 1.76),
    clav=(0.02, 0.0, 1.41), shoulder=(0.185, 0.012, 1.43), elbow=(0.205, 0.04, 1.148),
    wrist=(0.222, 0.0, 0.905), grip=(0.227, -0.012, 0.832),
    hip=(0.095, 0.0, 0.92), knee=(0.10, -0.015, 0.50), ankle=(0.10, 0.0, 0.085), toe=(0.11, -0.15, 0.03),
)
FWD = (0, -1, 0)

class Rig:
    pass

def build_mannequin(mats):
    rig = Rig()
    ad = bpy.data.armatures.new('mannequin')
    arm = link(bpy.data.objects.new('mannequin', ad))
    ad.display_type = 'STICK'
    bpy.context.view_layer.objects.active = arm
    arm.select_set(True)
    bpy.ops.object.mode_set(mode='EDIT')
    eb = ad.edit_bones

    def B(name, h, t, parent=None, connect=False, roll=FWD):
        b = eb.new(name)
        b.head, b.tail = V(h), V(t)
        if parent:
            b.parent = eb[parent]
            b.use_connect = connect
        b.align_roll(V(roll))
        return b

    B('pelvis', J['pelvis'], J['spine1'])
    B('spine1', J['spine1'], J['spine2'], 'pelvis', True)
    B('spine2', J['spine2'], J['chest'], 'spine1', True)
    B('chest', J['chest'], J['neck'], 'spine2', True)
    B('neck', J['neck'], J['head'], 'chest', True)
    B('head', J['head'], J['head_top'], 'neck', True)
    for sd, m in (('L', lambda p: p), ('R', lambda p: (-p[0], p[1], p[2]))):
        B('clavicle.' + sd, m(J['clav']), m(J['shoulder']), 'chest')
        B('upper_arm.' + sd, m(J['shoulder']), m(J['elbow']), 'clavicle.' + sd, True)
        B('forearm.' + sd, m(J['elbow']), m(J['wrist']), 'upper_arm.' + sd, True)
        B('hand.' + sd, m(J['wrist']), m(J['grip']), 'forearm.' + sd, True)
        B('thigh.' + sd, m(J['hip']), m(J['knee']), 'pelvis')
        B('shin.' + sd, m(J['knee']), m(J['ankle']), 'thigh.' + sd, True)
        B('foot.' + sd, m(J['ankle']), m(J['toe']), 'shin.' + sd, True, roll=(0, 0, 1))
    bpy.ops.object.mode_set(mode='OBJECT')
    for pb in arm.pose.bones:
        pb.rotation_mode = 'XYZ'

    # --- IK controls (world-space empties)
    ctl = bpy.data.collections.new('controls')
    bpy.context.scene.collection.children.link(ctl)
    rig.ctl = {}

    def empty(name, loc, size=0.05, shape='SPHERE'):
        e = bpy.data.objects.new(name, None)
        e.empty_display_type = shape
        e.empty_display_size = size
        e.location = loc
        e.rotation_mode = 'XYZ'
        ctl.objects.link(e)
        rig.ctl[name] = e
        return e

    for sd in 'LR':
        b = ad.bones
        empty('tgt_hand.' + sd, b['hand.' + sd].tail_local)
        empty('pole_elbow.' + sd, b['forearm.' + sd].head_local + V(0, 0.5, 0), 0.03, 'CUBE')
        ft = empty('tgt_foot.' + sd, b['shin.' + sd].tail_local, 0.06, 'ARROWS')
        empty('pole_knee.' + sd, b['shin.' + sd].head_local + V(0, -0.5, 0), 0.03, 'CUBE')
        # hand: rigid extension of forearm (neutral wrist), solved as part of a 3-bone chain
        h = arm.pose.bones['hand.' + sd]
        h.lock_ik_x = h.lock_ik_y = h.lock_ik_z = True
        c = h.constraints.new('IK')
        c.target = rig.ctl['tgt_hand.' + sd]
        c.pole_target = rig.ctl['pole_elbow.' + sd]
        c.chain_count = 3
        c.use_tail = True
        # elbow / knee are hinges
        for bn in ('forearm.' + sd, 'shin.' + sd):
            pb = arm.pose.bones[bn]
            pb.lock_ik_y = pb.lock_ik_z = True
        c = arm.pose.bones['shin.' + sd].constraints.new('IK')
        c.target = ft
        c.pole_target = rig.ctl['pole_knee.' + sd]
        c.chain_count = 2
        c.use_tail = True
        c = arm.pose.bones['foot.' + sd].constraints.new('COPY_ROTATION')
        c.target = ft
        c.target_space = c.owner_space = 'WORLD'

    # foot target rest orientation == foot bone rest orientation, so spec rotations are deltas from standing.
    for sd in 'LR':
        rest = ad.bones['foot.' + sd].matrix_local.to_3x3()
        rig.ctl['tgt_foot.' + sd]['rest_rot'] = list(rest.to_euler('XYZ'))
        rig.ctl['tgt_foot.' + sd].rotation_euler = rest.to_euler('XYZ')

    rig.arm = arm
    rig.parts = {}
    build_body_meshes(rig, mats)
    calibrate_poles(rig)
    return rig

def parent_to_bone(ob, arm, bone):
    b = arm.data.bones[bone]
    ob.parent = arm
    ob.parent_type = 'BONE'
    ob.parent_bone = bone
    ob.matrix_parent_inverse = (arm.matrix_world @ b.matrix_local @ Matrix.Translation((0, b.length, 0))).inverted()
    ob.matrix_basis = Matrix.Identity(4)

def build_body_meshes(rig, mats):
    arm = rig.arm
    coll = bpy.data.collections.new('body')
    bpy.context.scene.collection.children.link(coll)

    def part(name, bm, bone, group, mat='clay'):
        ob = finish_mesh(name, bm, mats[mat])
        bpy.context.scene.collection.objects.unlink(ob)
        coll.objects.link(ob)
        parent_to_bone(ob, arm, bone)
        ob['group'] = group
        rig.parts[name] = ob
        return ob

    X = (1, 0, 0)
    # torso
    part('pelvis', lathe_bm((0, 0.008, 0.845), (0, 0.004, 1.045), capsule_prof(0.20, 0.112, 0.118, 0.042, 0.36, 0.55, 0.45),
                            X, 1.0, 0.72), 'pelvis', 'pelvis')
    part('abdomen', lathe_bm((0, 0.0, 1.0), (0, 0.004, 1.17), capsule_prof(0.17, 0.104, 0.106, 0.0, 0.5, 0.5, 0.5),
                             X, 1.0, 0.74), 'spine1', 'abs')
    part('ribs', lathe_bm((0, 0.005, 1.12), (0, 0.004, 1.29), capsule_prof(0.17, 0.108, 0.116, 0.0, 0.5, 0.5, 0.5),
                          X, 1.0, 0.72), 'spine2', 'abs')
    part('chest', lathe_bm((0, 0.004, 1.235), (0, 0.012, 1.485), capsule_prof(0.25, 0.128, 0.108, 0.052, 0.64, 0.45, 0.62),
                           X, 1.0, 0.70), 'chest', 'chest')
    part('neck', lathe_bm((0, 0.014, 1.43), (0, 0.006, 1.575), capsule_prof(0.145, 0.044, 0.041, 0, 0.5, 1, 1)), 'neck', 'neck')
    part('head', lathe_bm((0, -0.008, 1.60), (0, -0.014, 1.678), capsule_prof(0.078, 0.074, 0.088, 0.012, 0.6, 1.0, 1.0),
                          X, 0.86, 1.0), 'head', 'head')
    for sd, m in (('L', 1), ('R', -1)):
        P = lambda k: (J[k][0] * m, J[k][1], J[k][2])
        def lat(v):
            return (v[0] * m, v[1], v[2])
        part('upper_arm.' + sd, lathe_bm(P('shoulder'), P('elbow'), capsule_prof(0.283, 0.054, 0.041, 0.006, 0.35, 0.4, 0.4),
                                         FWD, 1.0, 0.95), 'upper_arm.' + sd, 'upper_arm')
        part('forearm.' + sd, lathe_bm(P('elbow'), P('wrist'), capsule_prof(0.245, 0.043, 0.030, 0.007, 0.25, 0.4, 0.4),
                                       FWD, 0.9, 1.0), 'forearm.' + sd, 'forearm')
        hb = lathe_bm(P('wrist'), P('grip'), capsule_prof(0.074, 0.031, 0.040, 0.004, 0.6, 0.7, 1.15, 8, 6), FWD, 1.0, 0.80)
        part('hand.' + sd, hb, 'hand.' + sd, 'hand')
        part('thigh.' + sd, lathe_bm(P('hip'), P('knee'), capsule_prof(0.42, 0.088, 0.056, 0.008, 0.3, 0.5, 0.45),
                                     FWD, 1.0, 1.04), 'thigh.' + sd, 'thigh')
        part('shin.' + sd, lathe_bm(P('knee'), P('ankle'), capsule_prof(0.415, 0.053, 0.036, 0.011, 0.22, 0.4, 0.5),
                                    FWD, 1.0, 1.05), 'shin.' + sd, 'shin')
        part('foot.' + sd, lathe_bm(lat((0.10, 0.045, 0.040)), lat((0.11, -0.175, 0.034)),
                                    capsule_prof(0.22, 0.040, 0.039, 0.006, 0.55, 1.0, 0.9), X, 1.12, 0.78), 'foot.' + sd, 'foot')
        # ball joints (slightly darker clay)
        for nm, k, r, bone in (('j_shoulder', 'shoulder', 0.055, 'upper_arm'), ('j_elbow', 'elbow', 0.040, 'forearm'),
                               ('j_wrist', 'wrist', 0.030, 'hand'), ('j_hip', 'hip', 0.072, 'thigh'),
                               ('j_knee', 'knee', 0.054, 'shin'), ('j_ankle', 'ankle', 0.039, 'foot')):
            part(nm + '.' + sd, sphere_bm(P(k), r), bone + '.' + sd, nm[2:], 'joint')

def calibrate_poles(rig):
    """Find each IK constraint's pole_angle empirically (the one that makes the joint point at its pole)."""
    arm, c = rig.arm, rig.ctl
    dg = bpy.context.evaluated_depsgraph_get()
    for sd, s in (('L', 1), ('R', -1)):
        tests = [
            ('hand.' + sd, 'upper_arm.' + sd, 'forearm.' + sd, 'tgt_hand.' + sd, 'pole_elbow.' + sd,
             V(0.25 * s, -0.25, 1.30), V(0.6 * s, 0.6, 1.0)),
            ('shin.' + sd, 'thigh.' + sd, 'shin.' + sd, 'tgt_foot.' + sd, 'pole_knee.' + sd,
             V(0.12 * s, 0.10, 0.45), V(0.2 * s, -0.8, 0.7)),
        ]
        for owner, root, mid, tgt, pole, tpos, ppos in tests:
            con = [k for k in arm.pose.bones[owner].constraints if k.type == 'IK'][0]
            c[tgt].location = tpos
            c[pole].location = ppos
            best = None
            for ang in (0, 90, -90, 180):
                con.pole_angle = rad(ang)
                bpy.context.view_layer.update()
                ev = arm.evaluated_get(dg).pose.bones
                r0 = ev[root].head.copy()
                m0 = ev[mid].head.copy()
                ax = (tpos - r0).normalized()
                vm = m0 - r0
                vm -= ax * vm.dot(ax)
                vp = ppos - r0
                vp -= ax * vp.dot(ax)
                score = vm.normalized().dot(vp.normalized())
                if best is None or score > best[0]:
                    best = (score, ang)
            con.pole_angle = rad(best[1])
            print(f'[gifrig] pole {owner}: {best[1]} deg (score {best[0]:.3f})')
    for sd in 'LR':
        c['tgt_hand.' + sd].location = arm.data.bones['hand.' + sd].tail_local
        c['tgt_foot.' + sd].location = arm.data.bones['shin.' + sd].tail_local
    bpy.context.view_layer.update()

# ----------------------------------------------------------------------------- props
class Prop:
    def __init__(self, pid, kind, root):
        self.id, self.kind, self.root = pid, kind, root
        self.parts = []
        self.grip_axis = V(1, 0, 0)

def prop_root(pid):
    e = link(bpy.data.objects.new('prop_' + pid, None))
    e.empty_display_size = 0.1
    e.rotation_mode = 'XYZ'
    return e

def add_part(prop, name, bm, mat, sharp=30, parent=None):
    ob = finish_mesh(f'{prop.id}_{name}', bm, mat, True, sharp)
    ob.parent = parent or prop.root
    prop.parts.append(ob)
    return ob

def prop_mat(M, mk):
    """Material by key, or an ad-hoc colour '#rrggbb' (created once, cached in M)."""
    if mk not in M and str(mk).startswith('#'):
        M[mk] = mat_principled(mk, mk, 0.55, 0, 0.35)
    return M[mk]

def make_prop(spec, mats):
    pid, kind = spec['id'], spec['type']
    root = prop_root(pid)
    p = Prop(pid, kind, root)
    M = mats
    if kind == 'barbell':
        half = spec.get('length', 1.9) / 2
        pr = spec.get('plate_r', 0.17)
        bm = cyl_bm((-half + 0.22, 0, 0), (half - 0.22, 0, 0), 0.0135, 24)
        for s in (-1, 1):
            bm = cyl_bm((s * (half - 0.24), 0, 0), (s * half, 0, 0), 0.025, 24, bm, 0.004)
            bm = cyl_bm((s * (half - 0.26), 0, 0), (s * (half - 0.235), 0, 0), 0.034, 24, bm, 0.004)  # collar
        add_part(p, 'bar', bm, M['steel'])
        n = spec.get('plates', 2)
        bm = None
        for s in (-1, 1):
            x = half - 0.23
            for i in range(n):
                r = pr if i == 0 else pr * 0.82
                th = 0.034 if i == 0 else 0.028
                bm = cyl_bm((s * x, 0, 0), (s * (x + th), 0, 0), r, 48, bm, 0.006)
                x += th + 0.004
        if bm:
            add_part(p, 'plates', bm, M['plate'])
        p.half = half
    elif kind == 'dumbbell':
        hl = spec.get('handle', 0.13) / 2
        hr = spec.get('head_r', 0.048)
        bm = cyl_bm((-hl - 0.01, 0, 0), (hl + 0.01, 0, 0), 0.0145, 24)
        add_part(p, 'handle', bm, M['steel'])
        bm = None
        for s in (-1, 1):
            bm = cyl_bm((s * hl, 0, 0), (s * (hl + 0.055), 0, 0), hr, 6 if spec.get('hex', True) else 32, bm, 0.006)
        add_part(p, 'heads', bm, M['plate'], 40)
    elif kind == 'kettlebell':
        bm = sphere_bm((0, 0, -0.13), 0.085, scale=(1, 1, 0.95))
        bm = cyl_bm((0, 0, -0.22), (0, 0, -0.205), 0.06, 32, bm)
        add_part(p, 'bell', bm, M['plate'])
        bm = torus_bm((0, 0, -0.07), 0.06, 0.012, axis=(0, 1, 0), arc=0.5)
        add_part(p, 'handle', bm, M['plate'])
    elif kind in ('bench', 'incline'):
        L, W, top = spec.get('length', 1.15), spec.get('width', 0.29), spec.get('height', 0.44)
        if kind == 'bench':
            bm = box_bm((0, 0, top - 0.04), (W, L, 0.08), 0.025)
        else:
            ang = spec.get('angle', 35)
            seat = box_bm((0, -0.28, top - 0.04), (W, 0.36, 0.08), 0.025)
            a = rad(ang)
            bl = spec.get('back_len', 0.78)
            c = V(0, -0.10 + math.cos(a) * bl / 2, top - 0.04 + math.sin(a) * bl / 2)
            bm = box_bm(c, (W, bl, 0.08), 0.025, seat, rot=(ang, 0, 0))
        add_part(p, 'pad', bm, M['pad'])
        bm = None
        for y in (-L / 2 + 0.12, L / 2 - 0.12):
            bm = box_bm((0, y, (top - 0.08) / 2), (0.05, 0.05, top - 0.08), 0.006, bm)
            bm = box_bm((0, y, 0.02), (W + 0.12, 0.06, 0.04), 0.008, bm)
        bm = box_bm((0, 0, top - 0.095), (0.06, L - 0.2, 0.03), 0.006, bm)
        add_part(p, 'frame', bm, M['frame'])
    elif kind == 'cable_handle':
        half = spec.get('length', 0.30) / 2
        bm = cyl_bm((-half, 0, 0), (half, 0, 0), 0.015, 24, None, 0.004)
        bm = torus_bm((0, -0.03, 0), 0.025, 0.006, axis=(0, 0, 1), bm=bm)
        add_part(p, 'bar', bm, M['steel'])
        p.attach_local = V(0, -0.055, 0)
    elif kind == 'cable':
        # unit-length thin cylinder along +Y, stretched to target each frame by STRETCH_TO
        bm = cyl_bm((0, 0, 0), (0, 1, 0), spec.get('r', 0.0045), 12)
        ob = add_part(p, 'line', bm, M['frame'], None)
        p.line = ob
    elif kind == 'band':
        bm = box_bm((0, 0.5, 0), (0.035, 1.0, 0.004), 0.0)
        ob = add_part(p, 'line', bm, M['rubber'], None)
        p.line = ob
    elif kind == 'pulley':  # root on the floor; wheel at 'wheel' height
        h, wh = spec.get('column', 0.55), spec.get('wheel', 0.30)
        bm = box_bm((0, -0.11, h / 2), (0.16, 0.12, h), 0.01)
        bm = box_bm((0, -0.02, 0.025), (0.42, 0.36, 0.05), 0.01, bm)
        bm = box_bm((0, -0.06, wh), (0.06, 0.10, 0.05), 0.006, bm)
        add_part(p, 'frame', bm, M['frame'])
        bm = cyl_bm((-0.014, 0, wh), (0.014, 0, wh), 0.05, 32, None, 0.004)
        add_part(p, 'wheel', bm, M['steel'])
        p.wheel_local = V(0, 0, wh)
    elif kind == 'footplate':
        bm = None
        for s in (-1, 1):
            bm = box_bm((s * spec.get('spread', 0.13), 0, 0), (0.12, 0.025, 0.26), 0.008, bm)
        bm = box_bm((0, 0.03, -0.02), (2 * spec.get('spread', 0.13) + 0.06, 0.03, 0.05), 0.006, bm)
        add_part(p, 'plates', bm, M['frame'])
        post_h = spec.get('pos', [0, 0, 0.3])[2]
        a = rad(spec.get('rot', [0, 0, 0])[0])
        ctr = Euler((-a, 0, 0)).to_matrix() @ V(0, -0.05, -post_h / 2)  # world-vertical post, local coords
        bm = box_bm(ctr, (0.05, 0.05, post_h), 0.006, rot=(-spec.get('rot', [0, 0, 0])[0], 0, 0))
        post = add_part(p, 'post', bm, M['frame'])
    elif kind == 'seat':
        top = spec.get('height', 0.42)
        bm = box_bm((0, 0, top - 0.035), (0.30, spec.get('length', 0.42), 0.07), 0.02)
        add_part(p, 'pad', bm, M['pad'])
        bm = box_bm((0, 0, (top - 0.07) / 2), (0.07, 0.07, top - 0.07), 0.006)
        bm = box_bm((0, spec.get('rail_off', 0.0), 0.02), (0.08, spec.get('rail', 1.4), 0.04), 0.006, bm)
        add_part(p, 'frame', bm, M['frame'])
    elif kind == 'pullup_bar':
        h, w = spec.get('height', 2.25), spec.get('width', 1.2)
        add_part(p, 'bar', cyl_bm((-w / 2, 0, h), (w / 2, 0, h), 0.016, 24), M['steel'])
        bm = None
        for s in (-1, 1):
            bm = box_bm((s * w / 2, 0, h / 2), (0.06, 0.06, h + 0.04), 0.006, bm)
        add_part(p, 'frame', bm, M['frame'])
    elif kind == 'box':
        sz = spec.get('size', [0.6, 0.5, 0.5])
        add_part(p, 'box', box_bm((0, 0, sz[2] / 2), sz, 0.02), M['pad'])
    elif kind == 'mat':
        sz = spec.get('size', [0.62, 1.85, 0.012])
        add_part(p, 'mat', box_bm((0, 0, sz[2] / 2), sz, 0.005), M['mat'])
    elif kind == 'legcurl':
        # prone leg-curl machine. Root = machine origin on the floor; 'lever' child pivots about X at the knee axis.
        top, L = spec.get('height', 0.70), spec.get('length', 1.20)
        y1 = spec.get('pad_end', 0.36)
        bm = box_bm((0, y1 - L / 2, top - 0.045), (0.32, L, 0.09), 0.03)
        add_part(p, 'pad', bm, M['pad'])
        bm = box_bm((0, y1 - L / 2, top - 0.11), (0.08, L - 0.15, 0.04), 0.006)
        for y in (y1 - L + 0.15, y1 - 0.12):
            bm = box_bm((0, y, (top - 0.11) / 2), (0.06, 0.06, top - 0.11), 0.006, bm)
            bm = box_bm((0, y, 0.02), (0.45, 0.07, 0.04), 0.008, bm)
        hy = y1 - L + 0.05
        for s in (-1, 1):  # front grips
            bm = box_bm((s * 0.19, hy + 0.02, top - 0.09), (0.05, 0.03, 0.03), 0.005, bm)
        bm = cyl_bm((-0.24, y1 + 0.05, top - 0.02), (-0.18, y1 + 0.05, top - 0.02), 0.03, 24, bm)
        add_part(p, 'frame', bm, M['frame'])
        bm = None
        for s in (-1, 1):
            bm = cyl_bm((s * 0.21, hy, top - 0.13), (s * 0.21, hy, top - 0.05), 0.016, 16, bm)
        add_part(p, 'grips', bm, M['foam'])
        p.grip_points = [V(0.21, hy, top - 0.09), V(-0.21, hy, top - 0.09)]
        lever = link(bpy.data.objects.new(pid + '_lever', None))
        lever.parent = root
        lever.rotation_mode = 'XYZ'
        lever.empty_display_size = 0.05
        piv = V(spec.get('pivot', [0, y1 + 0.08, top + 0.06]))
        lever.location = piv
        p.lever = lever
        rr, rl = spec.get('roller_r', 0.045), spec.get('roller_at', [0, 0.385, 0.088])
        rl = V(rl)
        bm = cyl_bm((-0.25, 0, 0), (-0.19, 0, 0), 0.032, 24)
        bm = box_bm((-0.235, rl.y / 2, rl.z / 2), (0.03, rl.length, 0.035), 0.006, bm,
                    rot=(math.degrees(math.atan2(rl.z, rl.y)), 0, 0))
        bm = cyl_bm((-0.25, rl.y, rl.z), (0.2, rl.y, rl.z), 0.012, 16, bm)
        add_part(p, 'arm', bm, M['frame'], 30, lever)
        bm = cyl_bm((-0.19, rl.y, rl.z), (0.19, rl.y, rl.z), rr, 32, None, 0.012)
        add_part(p, 'roller', bm, M['foam'], 30, lever)
    elif kind == 'assembly':
        # generic machine/prop built from primitives in the prop's local frame, grouped by material:
        #   {"box": [cx,cy,cz], "size": [sx,sy,sz], "rot": [rx,ry,rz], "bevel": 0.01, "mat": "pad"}
        #   {"cyl": [[x0,y0,z0], [x1,y1,z1]], "r": 0.02, "r1": null, "bevel": 0.0, "mat": "frame"}
        #   {"sphere": [cx,cy,cz], "r": 0.05, "mat": "foam"}
        # "grip_axis": [x,y,z] sets the axis used by pose "grip".
        groups = {}
        for q in spec.get('parts', []):
            mk = q.get('mat', 'frame')
            bm = groups.get(mk)
            if 'box' in q:
                bm = box_bm(q['box'], q['size'], q.get('bevel', 0.01), bm, rot=q.get('rot'))
            elif 'cyl' in q:
                bm = cyl_bm(q['cyl'][0], q['cyl'][1], q.get('r', 0.02), q.get('seg', 32), bm, q.get('bevel', 0.0),
                            q.get('r1'))
            elif 'sphere' in q:
                bm = merge_bm(bm, sphere_bm(q['sphere'], q.get('r', 0.05), scale=q.get('scale', (1, 1, 1))))
            elif 'torus' in q:  # {"torus": [cx,cy,cz], "R": 0.09, "r": 0.014, "axis": [0,1,0], "arc": 1.0}
                bm = torus_bm(q['torus'], q.get('R', 0.09), q.get('r', 0.014), axis=q.get('axis', (0, 1, 0)), bm=bm,
                              arc=q.get('arc', 1.0))
            groups[mk] = bm
        for mk, bm in groups.items():
            add_part(p, mk, bm, prop_mat(M, mk))
    elif kind == 'rope':
        # flexible line re-shaped every frame (after IK) through "pts": effector names ("hand", "hand_r",
        # "prop:knot", "bone:x") or [x,y,z]. Optional "sag" (m) per segment. "wave": {"amp","waves","phase",
        # "decay","drop"} turns a 2-point rope (pts[0] = hand end, pts[1] = floor anchor) into a battle rope with a
        # travelling wave; pose props.<id>.phase (cycles, lerped like any value) advances it.
        # "swing": {"r", "shape", "phase"} turns a 2-point rope (pts = the two hand ends) into a jump rope: an arch of
        # depth r hanging off the hand-to-hand line, spun about that line by pose props.<id>.phase (0 = straight down,
        # +phase turns it by the right-hand rule about pts[0] -> pts[1]).
        W = spec.get('wave')
        SW = spec.get('swing')
        if SW:
            W = None
        nseg = spec.get('n', 48 if W else (32 if SW else 10))
        cu = bpy.data.curves.new(pid + '_rope', 'CURVE')
        cu.dimensions = '3D'
        cu.bevel_depth = spec.get('r', 0.012)
        cu.bevel_resolution = 3
        cu.use_fill_caps = True
        npts = nseg + 1 if (W or SW) else (len(spec['pts']) - 1) * nseg + 1
        cu.splines.new('POLY').points.add(npts - 1)
        cu.materials.append(prop_mat(M, spec.get('mat', 'rubber')))
        p.parts.append(link(bpy.data.objects.new(pid + '_rope', cu)))

        def update(S, st, p=p, spec=spec, cu=cu, W=W, nseg=nseg, SW=SW):
            pts = [effector_point(S, q) if isinstance(q, str) else V(q) for q in spec['pts']]
            out = []
            if SW:
                h0, h1, r = pts[0], pts[1], cu.bevel_depth
                ax = (h1 - h0).normalized()
                dn = V(0, 0, -1) - ax * (-ax.z)
                dn = dn.normalized() if dn.length > 1e-6 else V(0, 1, 0)
                ph = st.get('props', {}).get(p.id, {}).get('phase', 0) + SW.get('phase', 0)
                dn = Quaternion(ax, 2 * math.pi * ph) @ dn
                for i in range(nseg + 1):
                    s = i / nseg
                    q = h0.lerp(h1, s) + dn * (SW.get('r', 0.9) * math.sin(math.pi * s) ** SW.get('shape', 0.55))
                    q.z = max(r, q.z)
                    out.append(q)
            elif W:
                h, a, r = pts[0], pts[1], cu.bevel_depth
                ph = st.get('props', {}).get(p.id, {}).get('phase', 0) + W.get('phase', 0)
                amp, nw = W.get('amp', 0.12), W.get('waves', 2.0)
                c0 = math.cos(2 * math.pi * ph)
                for i in range(nseg + 1):
                    s = i / nseg
                    q = h.lerp(a, s)
                    q.z = max(r, r + (h.z - r - amp * c0) * (1 - s) ** W.get('drop', 2.0) +
                              amp * (1 - s) ** W.get('decay', 1.0) * math.cos(2 * math.pi * (ph - nw * s)))
                    out.append(q)
            else:
                for a, b in zip(pts, pts[1:]):
                    for i in range(nseg + (1 if b is pts[-1] else 0)):
                        t = i / nseg
                        q = a.lerp(b, t)
                        q.z -= spec.get('sag', 0.0) * 4 * t * (1 - t)
                        out.append(q)
            for pt, q in zip(cu.splines[0].points, out):
                pt.co = (q.x, q.y, q.z, 1)

        def keyframe(f, cu=cu):
            for pt in cu.splines[0].points:
                pt.keyframe_insert('co', frame=f)
        p.update, p.keyframe = update, keyframe
    else:
        raise ValueError('unknown prop type ' + kind)
    if 'grip_axis' in spec:  # any prop: override the local axis used by pose "grip"
        p.grip_axis = V(spec['grip_axis'])
    if 'attach_local' in spec:  # any prop: local point where a cable/band ending on this prop attaches
        p.attach_local = V(spec['attach_local'])
    root.location = spec.get('pos', [0, 0, 0])
    root.rotation_euler = [rad(a) for a in spec.get('rot', [0, 0, 0])]
    for ob in p.parts:
        ob['prop'] = pid
    return p

# ----------------------------------------------------------------------------- spec interpolation
def lerp(a, b, u):
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a + (b - a) * u
    if isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        return [lerp(x, y, u) for x, y in zip(a, b)]
    if isinstance(a, dict) and isinstance(b, dict):
        out = {}
        for k in set(a) | set(b):
            out[k] = lerp(a[k], b[k], u) if (k in a and k in b) else (a[k] if k in a else b[k])
        return out
    return a if u < 0.5 else b

def seq_keys(spec):
    """poses.seq = [pose, ...]: each key inherits everything from the previous one (deep merge); optional "u" places it in
    0..1 (default evenly spaced). Optional per-key "ease": "smooth" eases the segment that ends at that key."""
    out, prev = [], {}
    seq = spec['poses']['seq']
    for i, k in enumerate(seq):
        cur = merge_deep(prev, {kk: vv for kk, vv in k.items() if kk not in ('u', 'ease')})
        out.append((k.get('u', i / max(1, len(seq) - 1)), k.get('ease', spec.get('seq_ease', 'linear')), cur))
        prev = cur
    return out

def merge_deep(a, b):
    if isinstance(a, dict) and isinstance(b, dict):
        o = dict(a)
        for k, v in b.items():
            o[k] = merge_deep(a[k], v) if k in a else v
        return o
    return b

def apply_arcs(spec, S, E, st, u):
    for key, piv in spec.get('arcs', {}).items():
        if key in S and key in E and isinstance(S[key], list) and isinstance(E[key], list):
            pv = V(piv)
            v0, v1 = V(S[key]) - pv, V(E[key]) - pv
            q = Quaternion().slerp(v0.rotation_difference(v1), u)
            st[key] = list(pv + (q @ v0.normalized()) * (v0.length + (v1.length - v0.length) * u))

def pose_at(spec, u):
    P = spec['poses']
    if 'seq' in P:  # piecewise keyframes (see seq_keys); arcs apply per segment
        ks = spec.get('_seq') or seq_keys(spec)
        spec['_seq'] = ks
        u = min(max(u, ks[0][0]), ks[-1][0])
        for (u0, _, A), (u1, ez, B) in zip(ks, ks[1:]):
            if u <= u1 + 1e-9:
                t = (u - u0) / max(u1 - u0, 1e-9)
                if ez == 'smooth':
                    t = t * t * (3 - 2 * t)
                st = lerp(A, B, t)
                apply_arcs(spec, A, B, st, t)
                return st
        return dict(ks[-1][2])
    S, E = P['start'], P['end']
    if 'mid' in P:  # quadratic bezier passing through mid at u=0.5
        M = P['mid']
        C = lerp(lerp(S, E, 0.5), M, 2.0)  # C = 2M - (S+E)/2
        st = lerp(lerp(S, C, u), lerp(C, E, u), u)
    else:
        st = lerp(S, E, u)
    for key, piv in spec.get('arcs', {}).items():  # angular interpolation of an effector about a pivot
        if key in S and key in E:
            pv = V(piv)
            v0, v1 = V(S[key]) - pv, V(E[key]) - pv
            q = Quaternion().slerp(v0.rotation_difference(v1), u)
            st[key] = list(pv + (q @ v0.normalized()) * (v0.length + (v1.length - v0.length) * u))
    return st

def ease(i, n):
    return (1 - math.cos(2 * math.pi * i / n)) / 2

# ----------------------------------------------------------------------------- applying a pose
class Scene:
    pass

def bone_frame(ev, name):
    pb = ev.pose.bones[name]
    rest = pb.bone.matrix_local.to_3x3()
    return pb.head.copy(), pb.matrix.to_3x3() @ rest.inverted()

def apply_state(S, st):
    rig, arm = S.rig, S.rig.arm
    pbs = arm.pose.bones
    # torso FK
    pel = st.get('pelvis', {})
    R = Euler([rad(a) for a in pel.get('rot', [0, 0, 0])]).to_matrix()
    rest = arm.data.bones['pelvis'].matrix_local
    pbs['pelvis'].matrix = Matrix.Translation(V(pel.get('pos', J['pelvis']))) @ (R @ rest.to_3x3()).to_4x4()
    sp = st.get('spine', [0, 0, 0])
    if not isinstance(sp, list):
        sp = [sp / 3] * 3
    for bn, a in zip(('spine1', 'spine2', 'chest'), sp):
        pbs[bn].rotation_euler = (rad(a), 0, 0)
    tw = st.get('twist', 0)  # axial rotation spread over spine (deg)
    for bn in ('spine1', 'spine2', 'chest'):
        pbs[bn].rotation_euler[1] = rad(tw / 3)
    sb = st.get('side', 0)  # lateral flexion spread over spine (deg, + = bend to the figure's right)
    for bn in ('spine1', 'spine2', 'chest'):
        pbs[bn].rotation_euler[2] = rad(sb / 3)
    pbs['neck'].rotation_euler = (rad(st.get('neck', 0)), 0, 0)
    pbs['head'].rotation_euler = (rad(st.get('head', 0)), 0, 0)
    cl = st.get('clav', [0, 0])
    clr = st.get('clav_r', [cl[0], -cl[1]])
    pbs['clavicle.L'].rotation_euler = (rad(cl[0]), 0, rad(cl[1]))
    pbs['clavicle.R'].rotation_euler = (rad(clr[0]), 0, rad(clr[1]))
    for sd in 'LR':  # hand FK rotation is only used in hand_dir mode (see below); reset every state
        pbs['hand.' + sd].rotation_euler = (0, 0, 0)
    bpy.context.view_layer.update()
    ev = arm.evaluated_get(bpy.context.evaluated_depsgraph_get())

    # props (non hand-attached first)
    pstate = st.get('props', {})
    for pid, p in S.props.items():
        ps = pstate.get(pid, {})
        if 'attach' in ps:
            a = ps['attach']
            h, Rd = bone_frame(ev, a['bone'])
            p.root.location = h + Rd @ V(a.get('offset', [0, 0, 0]))
        elif 'pos' in ps:
            p.root.location = ps['pos']
        if 'rot' in ps:
            p.root.rotation_euler = [rad(x) for x in ps['rot']]
        if 'angle' in ps and hasattr(p, 'lever'):
            p.lever.rotation_euler = (rad(ps['angle']), 0, 0)
    bpy.context.view_layer.update()

    # hands
    hands = {}
    g = st.get('grip')
    if g:
        pr = S.props[g['prop']]
        Mw = pr.root.matrix_world
        ax = (Mw.to_3x3() @ pr.grip_axis).normalized()
        c = Mw.translation + Mw.to_3x3() @ V(g.get('center', [0, 0, 0]))
        hands['L'] = c + ax * g['half']
        hands['R'] = c - ax * g['half']
    def bone_pt(d, mirror=False):  # {"bone": name, "offset": [x,y,z]} offset in the standing frame, rotated with the bone
        bn, off = d['bone'], list(d.get('offset', [0, 0, 0]))
        if mirror:
            bn = bn[:-2] + ('.R' if bn.endswith('.L') else '.L') if bn[-2:] in ('.L', '.R') else bn
            off[0] = -off[0]
        h, Rd = bone_frame(ev, bn)
        return h + Rd @ V(off)
    if 'hand' in st:
        hl = st['hand']
        hands['L'] = bone_pt(hl) if isinstance(hl, dict) else V(hl)
        if 'hand_r' not in st:
            hands['R'] = bone_pt(hl, True) if isinstance(hl, dict) else V(mirror_v(hl))
    if 'hand_r' in st:
        hr = st['hand_r']
        hands['R'] = bone_pt(hr) if isinstance(hr, dict) else V(hr)
    for sd in 'LR':
        if sd in hands:
            rig.ctl['tgt_hand.' + sd].location = hands[sd]
    # hand_dir mode (e.g. palms flat on the floor): "hand_dir" = world direction wrist -> fingers, "palm" = world palm
    # normal (default down); right side mirrors unless *_r given. IK then aims the WRIST and the hand is set by FK.
    # Use it in every pose of a motion or none (constraint settings are not keyframed).
    hdirs = {}
    if 'hand_dir' in st:
        for sd in 'LR':
            k = '' if sd == 'L' else '_r'
            hd = V(st.get('hand_dir' + k, mirror_v(st['hand_dir']) if sd == 'R' else None)).normalized()
            pm = st.get('palm', [0, 0, -1])
            pm = V(st.get('palm' + k, mirror_v(pm) if sd == 'R' else pm))
            hdirs[sd] = (hd, pm)
    for sd in 'LR':
        con = [k for k in pbs['hand.' + sd].constraints if k.type == 'IK'][0]
        con.use_tail = sd not in hdirs
        con.chain_count = 3 if con.use_tail else 2  # without the tail the owner is not counted: keep clavicle out
        if sd in hdirs:
            rig.ctl['tgt_hand.' + sd].location = rig.ctl['tgt_hand.' + sd].location - \
                hdirs[sd][0] * arm.data.bones['hand.' + sd].length
    # feet
    for sd in 'LR':
        k = 'foot' if sd == 'L' else 'foot_r'
        pos = st.get(k, mirror_v(st['foot']) if (sd == 'R' and 'foot' in st) else None)
        if pos is not None:
            rig.ctl['tgt_foot.' + sd].location = pos
        kr = 'foot_rot' if sd == 'L' else 'foot_rot_r'
        rot = st.get(kr, mirror_rot(st['foot_rot']) if (sd == 'R' and 'foot_rot' in st) else [0, 0, 0])
        rest_rot = Euler(rig.ctl['tgt_foot.' + sd]['rest_rot']).to_matrix()
        rig.ctl['tgt_foot.' + sd].rotation_euler = (Euler([rad(a) for a in rot]).to_matrix() @ rest_rot).to_euler('XYZ')
    # poles: directions in the body's standing frame, rotated with chest (elbows) / pelvis (knees)
    poles = st.get('poles', {})
    _, Rc = bone_frame(ev, 'chest')
    _, Rp = bone_frame(ev, 'pelvis')
    for sd, s in (('L', 1), ('R', -1)):
        for joint, dflt, Rb, root_bone, tgt in (('elbow', (0.25, 1, -0.1), Rc, 'upper_arm', 'tgt_hand'),
                                                 ('knee', (0.1, -1, 0), Rp, 'thigh', 'tgt_foot')):
            # pole = [x,y,z] direction in the standing body frame (rotates with chest / pelvis), placed off the
            # limb's midpoint; or {"at": [x,y,z]} absolute world point. Right side mirrors unless *_r given.
            v = poles.get(joint + '_r') if sd == 'R' and (joint + '_r') in poles else poles.get(joint)
            mirror = sd == 'R' and (joint + '_r') not in poles
            if isinstance(v, dict):
                at = V(v['at'])
                if mirror:
                    at.x *= -1
                rig.ctl[f'pole_{joint}.{sd}'].location = at
                continue
            dv = V(v if v else dflt)
            if mirror:
                dv.x *= -1
            mid = (ev.pose.bones[f'{root_bone}.{sd}'].head + rig.ctl[f'{tgt}.{sd}'].location) / 2
            rig.ctl[f'pole_{joint}.{sd}'].location = mid + (Rb @ dv).normalized() * 0.6
    # hand-attached props
    for pid, p in S.props.items():
        at = p.spec.get('attach')
        if at in ('hand', 'hand_r', 'hands'):  # 'hands' = midpoint of both hand targets (one DB held two-handed)
            gp = lambda sd: V(hands[sd]) if sd in hands else rig.ctl['tgt_hand.' + sd].location  # grip pt (hand_dir-safe)
            p.root.location = (gp('L') + gp('R')) / 2 if at == 'hands' else gp('L' if at == 'hand' else 'R')
            ps = pstate.get(pid, {})
            if 'rot' in ps:
                p.root.rotation_euler = [rad(x) for x in ps['rot']]
    bpy.context.view_layer.update()
    for p in S.props.values():  # dynamic props (rope) re-shape after IK
        if hasattr(p, 'update'):
            p.update(S, st)
    if hdirs:  # FK hand orientation after the arm IK settled: local Y -> hand_dir, local X -> palm normal (L) / -palm (R)
        ev = arm.evaluated_get(bpy.context.evaluated_depsgraph_get())
        for sd, (hd, pm) in hdirs.items():
            xw = (pm if sd == 'L' else -pm)
            xw = (xw - hd * xw.dot(hd)).normalized()
            want = Matrix((xw, hd, xw.cross(hd))).transposed()
            cur = (arm.matrix_world.to_3x3() @ ev.pose.bones['hand.' + sd].matrix.to_3x3()).normalized()
            pbs['hand.' + sd].rotation_euler = (cur.inverted() @ want).to_euler('XYZ')
        bpy.context.view_layer.update()

def effector_point(S, name):
    """World position of a named point in the current evaluated state."""
    ev = S.rig.arm.evaluated_get(bpy.context.evaluated_depsgraph_get())
    if name in ('hand', 'hand_l'):
        return ev.pose.bones['hand.L'].tail.copy()
    if name == 'hand_r':
        return ev.pose.bones['hand.R'].tail.copy()
    if name in ('foot', 'foot_l', 'ankle'):
        return ev.pose.bones['shin.L'].tail.copy()
    if name == 'foot_r':
        return ev.pose.bones['shin.R'].tail.copy()
    if name.startswith('prop:'):
        pid = name[5:]
        sub = None
        if '.' in pid:
            pid, sub = pid.split('.', 1)
        p = S.props[pid]
        if sub:
            ob = [o for o in p.parts if o.name.endswith('_' + sub)][0]
            return ob.matrix_world @ (sum((V(v.co) for v in ob.data.vertices), Vector()) / len(ob.data.vertices))
        return p.root.matrix_world.translation.copy()
    if name.startswith('bone:'):
        return ev.pose.bones[name[5:]].head.copy()
    if name.startswith('tail:'):
        return ev.pose.bones[name[5:]].tail.copy()
    raise ValueError(name)

# ----------------------------------------------------------------------------- scene / look
CROPS = {
    'full': ['pelvis', 'spine1', 'spine2', 'chest', 'neck', 'head', 'upper_arm', 'forearm', 'hand', 'thigh', 'shin', 'foot'],
    'upper': ['pelvis', 'spine1', 'spine2', 'chest', 'neck', 'head', 'upper_arm', 'forearm', 'hand'],
    'arms': ['chest', 'neck', 'head', 'upper_arm', 'forearm', 'hand'],
    'lower': ['pelvis', 'thigh', 'shin', 'foot'],
    'core': ['pelvis', 'spine1', 'spine2', 'chest', 'neck', 'head', 'thigh', 'upper_arm', 'forearm'],
}
VIEWS = {'side': (0, 10), 'side_r': (180, 10), 'front': (-90, 8), 'three_quarter': (-40, 14),
         'three_quarter_r': (-140, 14), 'back': (90, 10), 'three_quarter_back': (40, 14)}

def setup_render(n_frames, res):
    sc = bpy.context.scene
    r = sc.render
    r.engine = 'BLENDER_EEVEE'
    r.resolution_x = r.resolution_y = res
    r.resolution_percentage = 100
    r.fps = 12
    r.film_transparent = False
    r.filter_size = 1.2
    r.image_settings.file_format = 'PNG'
    r.image_settings.color_mode = 'RGB'
    r.image_settings.color_depth = '8'
    r.image_settings.compression = 15
    sc.frame_start, sc.frame_end = 1, n_frames
    sc.view_settings.view_transform = 'Standard'
    sc.view_settings.look = 'None'
    sc.view_settings.exposure = 0
    sc.view_settings.gamma = 1
    ee = sc.eevee
    ee.taa_render_samples = 48
    ee.use_shadows = True
    ee.shadow_ray_count = 3
    ee.shadow_step_count = 12
    ee.use_raytracing = True
    try:
        ee.ray_tracing_method = 'SCREEN'
    except Exception:
        pass
    try:
        ee.use_fast_gi = True
        ee.fast_gi_distance = 0.6
    except Exception:
        pass
    w = bpy.data.worlds.new('bg')
    sc.world = w
    w.use_nodes = True
    bgn = w.node_tree.nodes['Background']
    bgn.inputs['Color'].default_value = srgb(COL['bg'])
    bgn.inputs['Strength'].default_value = 1.0

def make_floor(center, mats):
    """Floor: lit-diffuse turned into an emission so we control exactly how it fades into the background
    (lighter pool under the figure, soft contact shadow, exact #16161a at distance)."""
    m = bpy.data.materials.new('floor')
    m.use_nodes = True
    nt = m.node_tree
    nt.nodes.clear()
    N = nt.nodes.new
    dif = N('ShaderNodeBsdfDiffuse')
    dif.inputs['Color'].default_value = (1, 1, 1, 1)
    s2r = N('ShaderNodeShaderToRGB')
    nt.links.new(dif.outputs[0], s2r.inputs[0])
    bw = N('ShaderNodeRGBToBW')
    nt.links.new(s2r.outputs['Color'], bw.inputs[0])
    lit = N('ShaderNodeMapRange')  # light level -> 0..1 (1 = unshadowed)
    lit.inputs['From Min'].default_value = 0.0
    lit.inputs['From Max'].default_value = S_FLOOR_REF
    lit.clamp = True
    nt.links.new(bw.outputs[0], lit.inputs['Value'])
    tc = N('ShaderNodeTexCoord')
    sep = N('ShaderNodeSeparateXYZ')
    nt.links.new(tc.outputs['Object'], sep.inputs[0])
    comb = N('ShaderNodeCombineXYZ')
    nt.links.new(sep.outputs['X'], comb.inputs['X'])
    nt.links.new(sep.outputs['Y'], comb.inputs['Y'])
    ln = N('ShaderNodeVectorMath')
    ln.operation = 'LENGTH'
    nt.links.new(comb.outputs[0], ln.inputs[0])
    rad_ = N('ShaderNodeMapRange')
    rad_.interpolation_type = 'SMOOTHSTEP'
    rad_.inputs['From Min'].default_value = 0.35
    rad_.inputs['From Max'].default_value = 1.6
    rad_.inputs['To Min'].default_value = 1.0
    rad_.inputs['To Max'].default_value = 0.0
    nt.links.new(ln.outputs['Value'], rad_.inputs['Value'])
    pool = N('ShaderNodeMix')
    pool.data_type = 'RGBA'
    pool.blend_type = 'MULTIPLY'
    pool.inputs['Factor'].default_value = 1.0
    pool.inputs['A'].default_value = srgb(COL['floorlit'])
    # shadow strength fades with the pool too, so the far floor is exactly the background colour
    shf = N('ShaderNodeMath')
    shf.operation = 'MULTIPLY'
    inv = N('ShaderNodeMath')
    inv.operation = 'SUBTRACT'
    inv.inputs[0].default_value = 1.0
    nt.links.new(lit.outputs['Result'], inv.inputs[1])     # 1 - lit = shadow amount
    nt.links.new(inv.outputs[0], shf.inputs[0])
    shf.inputs[1].default_value = 0.62
    shm = N('ShaderNodeMath')
    shm.operation = 'SUBTRACT'
    shm.inputs[0].default_value = 1.0
    nt.links.new(shf.outputs[0], shm.inputs[1])
    shc = N('ShaderNodeCombineColor')
    for k in ('Red', 'Green', 'Blue'):
        nt.links.new(shm.outputs[0], shc.inputs[k])
    nt.links.new(shc.outputs[0], pool.inputs['B'])       # floorlit * shade
    mul = N('ShaderNodeMix')                              # bg -> shaded pool by radial falloff
    mul.data_type = 'RGBA'
    mul.inputs['A'].default_value = srgb(COL['bg'])
    nt.links.new(pool.outputs['Result'], mul.inputs['B'])
    nt.links.new(rad_.outputs['Result'], mul.inputs['Factor'])
    em = N('ShaderNodeEmission')
    nt.links.new(mul.outputs['Result'], em.inputs['Color'])
    out = N('ShaderNodeOutputMaterial')
    nt.links.new(em.outputs[0], out.inputs[0])
    bm = bmesh.new()
    bmesh.ops.create_grid(bm, x_segments=1, y_segments=1, size=6)
    ob = finish_mesh('floor', bm, m, False)
    ob.location = (center.x, center.y, 0)
    return ob

S_FLOOR_REF = 1.0  # set from the light rig

def make_lights(target, cam_dir, scale):
    """Soft 3-point rig placed relative to the camera so every view reads the same."""
    f = cam_dir.normalized()
    up = V(0, 0, 1)
    right = f.cross(up).normalized()
    up2 = right.cross(f)
    rigdef = [  # direction from target, distance, size, power
        ('key', (-f * 0.75 - right * 0.75 + up2 * 0.95), 4.0, 2.6, 300),
        ('fill', (-f * 0.85 + right * 0.95 + up2 * 0.15), 4.5, 3.5, 70),
        ('rim', (f * 0.95 + right * 0.45 + up2 * 0.85), 4.0, 1.8, 320),
        ('top', (up2 * 1.0 - f * 0.15), 4.0, 3.0, 50),
    ]
    obs = []
    for name, d, dist, size, power in rigdef:
        L = bpy.data.lights.new(name, 'AREA')
        L.shape = 'DISK'
        L.size = size * scale
        L.energy = power * scale * scale
        L.use_shadow = True
        L.use_shadow_jitter = True
        L.shadow_jitter_overblur = 10
        ob = link(bpy.data.objects.new(name, L))
        ob.location = target + d.normalized() * dist * scale
        ob.rotation_euler = (target - ob.location).to_track_quat('-Z', 'Y').to_euler()
        obs.append(ob)
    return obs

def fit_camera(points, yaw, pitch, lens, pad, aspect=1.0):
    """Perspective camera at (yaw, pitch) framing all points (square), iterated with true projection."""
    sc = bpy.context.scene
    cd = bpy.data.cameras.new('cam')
    cd.lens = lens
    cd.sensor_fit = 'HORIZONTAL'
    cam = link(bpy.data.objects.new('cam', cd))
    sc.camera = cam
    y, p = rad(yaw), rad(pitch)
    d = V(math.cos(p) * math.cos(y), math.cos(p) * math.sin(y), math.sin(p))  # target -> camera
    lo = V([min(q[i] for q in points) for i in range(3)])
    hi = V([max(q[i] for q in points) for i in range(3)])
    tgt = (lo + hi) / 2
    dist = 4.0
    for _ in range(8):
        cam.location = tgt + d * dist
        cam.rotation_euler = (-d).to_track_quat('-Z', 'Y').to_euler()
        bpy.context.view_layer.update()
        pr = [world_to_camera_view(sc, cam, q) for q in points]
        x0, x1 = min(q.x for q in pr), max(q.x for q in pr)
        y0, y1 = min(q.y for q in pr), max(q.y for q in pr)
        span = max(x1 - x0, y1 - y0)
        # recentre: move target in the camera plane
        mw = cam.matrix_world.to_3x3()
        fov_w = 2 * dist * math.tan(math.atan(18 / lens))
        tgt += mw @ V(((x0 + x1) / 2 - 0.5) * fov_w, ((y0 + y1) / 2 - 0.5) * fov_w, 0)
        dist *= span / (1 - 2 * pad)
    cam.location = tgt + d * dist
    bpy.context.view_layer.update()
    return cam, tgt, d, dist

# ----------------------------------------------------------------------------- arrow / hold indicator
def curve_obj(name, pts, r, mat):
    cu = bpy.data.curves.new(name, 'CURVE')
    cu.dimensions = '3D'
    cu.bevel_depth = r
    cu.bevel_resolution = 4
    cu.use_fill_caps = True
    cu.bevel_factor_mapping_start = cu.bevel_factor_mapping_end = 'SPLINE'
    sp = cu.splines.new('POLY')
    sp.points.add(len(pts) - 1)
    for i, q in enumerate(pts):
        sp.points[i].co = (q.x, q.y, q.z, 1)
    ob = link(bpy.data.objects.new(name, cu))
    cu.materials.append(mat)
    ob.visible_shadow = False
    return ob

def cone_obj(name, tip, direction, r, length, mat):
    bm = bmesh.new()
    bmesh.ops.create_cone(bm, cap_ends=True, segments=24, radius1=r, radius2=0.0, depth=length)
    bmesh.ops.translate(bm, vec=V(0, 0, -length / 2), verts=bm.verts)  # tip at origin
    ob = finish_mesh(name, bm, mat, True, 50)
    ob.location = tip
    ob.rotation_euler = direction.normalized().to_track_quat('Z', 'Y').to_euler()
    ob.visible_shadow = False
    return ob

def smooth_path(pts, it=2):
    for _ in range(it):
        q = [pts[0]] + [(pts[i - 1] + pts[i] * 2 + pts[i + 1]) / 4 for i in range(1, len(pts) - 1)] + [pts[-1]]
        pts = q
    return pts

def build_arrow(S, path, r, mat):
    """Static body along the travel path + one cone head per direction (shown on the matching half of the loop)."""
    L = sum((path[i + 1] - path[i]).length for i in range(len(path) - 1))
    hl = r * 6.5
    body = curve_obj('arrow_body', path, r, mat)
    t1 = (path[-1] - path[-3]).normalized()
    t0 = (path[0] - path[2]).normalized()
    head_end = cone_obj('arrow_head_end', path[-1] + t1 * hl * 0.25, t1, r * 2.8, hl, mat)
    head_start = cone_obj('arrow_head_start', path[0] + t0 * hl * 0.25, t0, r * 2.8, hl, mat)
    f = min(0.45, hl * 0.75 / L)
    return dict(body=body, end=head_end, start=head_start, trim=f, length=L)

def key_arrow(A, frame, outbound):
    cu = A['body'].data
    cu.bevel_factor_start = 0.0 if outbound else A['trim']
    cu.bevel_factor_end = 1.0 - A['trim'] if outbound else 1.0
    cu.keyframe_insert('bevel_factor_start', frame=frame)
    cu.keyframe_insert('bevel_factor_end', frame=frame)
    for k, vis in (('end', outbound), ('start', not outbound)):
        ob = A[k]
        ob.hide_render = not vis
        ob.hide_viewport = not vis
        ob.keyframe_insert('hide_render', frame=frame)
        ob.keyframe_insert('hide_viewport', frame=frame)

def build_hold(p0, p1, r, mat):
    body = curve_obj('hold_line', [p0, p1], r, mat)
    caps = []
    for i, q in enumerate((p0, p1)):
        bm = sphere_bm((0, 0, 0), r * 2.6)
        ob = finish_mesh(f'hold_cap{i}', bm, mat)
        ob.location = q
        ob.visible_shadow = False
        caps.append(ob)
    return dict(body=body, caps=caps, r=r)

# ----------------------------------------------------------------------------- main per-motion pipeline
def reset_scene():
    bpy.ops.wm.read_factory_settings(use_empty=True)

def build_materials(accent_groups):
    M = {}
    M['clay'] = mat_principled('clay', COL['clay'], 0.62, 0, 0.3)
    M['joint'] = mat_principled('joint', COL['joint'], 0.6, 0, 0.3)
    M['accent'] = mat_principled('accent', COL['accent'], 0.6, 0, 0.3)
    M['steel'] = mat_principled('steel', COL['steel'], 0.32, 0.85, 0.5)
    M['plate'] = mat_principled('plate', COL['plate'], 0.45, 0.2, 0.4)
    M['pad'] = mat_principled('pad', COL['pad'], 0.5, 0, 0.35)
    M['frame'] = mat_principled('frame', COL['frame'], 0.4, 0.6, 0.4)
    M['foam'] = mat_principled('foam', COL['foam'], 0.7, 0, 0.2)
    M['mat'] = mat_principled('mat', COL['mat'], 0.8, 0, 0.2)
    M['rubber'] = mat_principled('rubber', COL['rubber'], 0.6, 0, 0.3)
    M['arrow'] = mat_emit('arrow', COL['arrow'], 1.0)
    return M

def load_spec(key):
    with open(os.path.join(MOTIONS, key + '.json')) as fh:
        sp = json.load(fh)
    sp.setdefault('key', key)
    return sp

def render_motion(key, args):
    t0 = time.time()
    spec = load_spec(key)
    reset_scene()
    n = args.get('frames') or spec.get('frames', 16)
    res = args.get('res') or spec.get('res', 320)
    setup_render(n, res)
    mats = build_materials(spec.get('accent', []))
    S = Scene()
    S.rig = build_mannequin(mats)
    for ob in S.rig.parts.values():
        if ob['group'] in spec.get('accent', []):
            ob.data.materials[0] = mats['accent']
        if ob['group'] in spec.get('hide', []):
            ob.hide_render = True
    S.props = {}
    for ps in spec.get('props', []):
        p = make_prop(ps, mats)
        p.spec = ps
        S.props[ps['id']] = p
    # cable / band wiring: stretch a line from a fixed point to a prop's attach point
    for ps in spec.get('props', []):
        if ps['type'] in ('cable', 'band'):
            p = S.props[ps['id']]
            tgt = link(bpy.data.objects.new(ps['id'] + '_to', None))
            src = S.props[ps['to']]
            tgt.parent = src.root
            tgt.location = getattr(src, 'attach_local', V(0, 0, 0))
            fr_ = ps['from']
            if isinstance(fr_, str):  # e.g. "pulley" -> that prop's wheel
                q = S.props[fr_]
                fr_ = (Matrix.Translation(q.root.location) @ q.root.rotation_euler.to_matrix().to_4x4()) @ \
                    getattr(q, 'wheel_local', V(0, 0, 0))
            p.root.location = fr_
            c = p.line.constraints.new('STRETCH_TO')
            c.target = tgt
            c.rest_length = 1.0
            c.volume = 'NO_VOLUME'
            c.keep_axis = 'PLANE_X'

    # ---- sample motion for framing + arrow path
    framing = []
    crop = spec.get('crop', 'full')
    groups = crop if isinstance(crop, list) else CROPS.get(crop, CROPS['full'])
    bones = [b for b in S.rig.arm.pose.bones if b.name.split('.')[0] in groups]
    arrow = spec.get('arrow', {'type': 'none'})
    path = []
    NS = 24
    for i in range(NS + 1):
        u = i / NS
        apply_state(S, pose_at(spec, u))
        ev = S.rig.arm.evaluated_get(bpy.context.evaluated_depsgraph_get())
        for b in bones:
            framing += [ev.pose.bones[b.name].head.copy(), ev.pose.bones[b.name].tail.copy()]
        for nm in spec.get('frame_points', []):
            framing.append(effector_point(S, nm))
        rg = arrow.get('range', [0, 1])
        if arrow.get('type', 'travel') == 'travel' and 'points' not in arrow and rg[0] - 1e-9 <= u <= rg[1] + 1e-9:
            q = effector_point(S, arrow['follow'])
            if 'radial' in arrow:
                pv = V(arrow['radial']['pivot'])
                q = pv + (q - pv) * (1 + arrow['radial']['d'] / max((q - pv).length, 1e-6))
            path.append(q + V(arrow.get('offset', [0, 0, 0])))
    for q in spec.get('frame_extra', []):
        framing.append(V(q))
    if 'points' in arrow:  # static arrow along given world points (e.g. direction of travel for in-place cycles)
        path = [V(q) for q in arrow['points']]
        if len(path) == 2:
            path = [path[0].lerp(path[1], k / 8) for k in range(9)]
    # extra arrows (additive): spec "extra_arrows": [arrow spec, ...] -- same keys as "arrow" (follow/offset/radial/
    # range/points/oneway), plus optional "show": [u0, u1] = only visible on frames whose u lies inside.
    xpaths = []
    for xa in spec.get('extra_arrows', []):
        if 'points' in xa:
            xp = [V(q) for q in xa['points']]
            if len(xp) == 2:
                xp = [xp[0].lerp(xp[1], k / 8) for k in range(9)]
        else:
            xp, xr = [], xa.get('range', [0, 1])
            for i in range(NS + 1):
                apply_state(S, pose_at(spec, xr[0] + (xr[1] - xr[0]) * i / NS))
                q = effector_point(S, xa['follow'])
                if 'radial' in xa:
                    pv = V(xa['radial']['pivot'])
                    q = pv + (q - pv) * (1 + xa['radial']['d'] / max((q - pv).length, 1e-6))
                xp.append(q + V(xa.get('offset', [0, 0, 0])))
        xpaths.append((xa, xp))
        framing += xp
    # body thickness margin
    thick = spec.get('thickness', 0.11)
    fr = []
    for q in framing:
        for dq in ((thick, 0, 0), (-thick, 0, 0), (0, thick, 0), (0, -thick, 0), (0, 0, thick), (0, 0, -thick)):
            fr.append(q + V(dq))
    fr += path
    view = args.get('view') or spec.get('view', 'side')
    yaw, pitch = VIEWS[view] if isinstance(view, str) else (view['yaw'], view['pitch'])
    cam, tgt, cdir, dist = fit_camera(fr, yaw, pitch, spec.get('lens', 70), spec.get('pad', 0.06))
    extent = 2 * dist * math.tan(math.atan(18 / spec.get('lens', 70)))  # frame width at target (m)
    sc_light = max(0.6, dist / 4.5)
    make_lights(tgt, -cdir, sc_light)
    global S_FLOOR_REF
    S_FLOOR_REF = spec.get('floor_ref', 0.55)
    floor_c = V(spec.get('floor_center', [tgt.x, tgt.y, 0]))
    if spec.get('floor', True):
        make_floor(floor_c, mats)

    # ---- arrow / hold
    r = extent * spec.get('arrow_r', 0.0085)
    A = H = None
    XA = [(xa, build_arrow(S, smooth_path(xp), r, mats['arrow'])) for xa, xp in xpaths if len(xp) > 2]
    if arrow.get('type', 'travel') == 'travel' and len(path) > 2:
        A = build_arrow(S, smooth_path(path), r, mats['arrow'])
    elif arrow.get('type') == 'hold':
        def pt(k):
            return effector_point(S, k) + V(arrow.get('offset', [0, 0, 0]))
        apply_state(S, pose_at(spec, 0))
        H = build_hold(pt(arrow['from']), pt(arrow['to']), r * 0.8, mats['arrow'])

    # ---- bake keys
    frames = list(range(n)) if not args.get('preview') else [0, n // 4, n // 2]
    for i in range(n):
        u = (i / n) if spec.get('cycle') else ease(i, n)  # cycle: seq runs 0->1 once per loop (last key == first)
        apply_state(S, pose_at(spec, u))
        f = i + 1
        arm = S.rig.arm
        for pb in arm.pose.bones:
            pb.keyframe_insert('location', frame=f)
            pb.keyframe_insert('rotation_euler', frame=f)
        for e in S.rig.ctl.values():
            e.keyframe_insert('location', frame=f)
            e.keyframe_insert('rotation_euler', frame=f)
        for p in S.props.values():
            p.root.keyframe_insert('location', frame=f)
            p.root.keyframe_insert('rotation_euler', frame=f)
            if hasattr(p, 'lever'):
                p.lever.keyframe_insert('rotation_euler', frame=f)
            if hasattr(p, 'keyframe'):
                p.keyframe(f)
        if A:
            key_arrow(A, f, True if arrow.get('oneway') else i < n // 2)
        for xa, XA_ in XA:
            key_arrow(XA_, f, True if xa.get('oneway', arrow.get('oneway')) else i < n // 2)
            shw = xa.get('show')
            if shw and not (shw[0] - 1e-6 <= u <= shw[1] + 1e-6):
                for ob in (XA_['end'], XA_['start']):
                    ob.hide_render = ob.hide_viewport = True
                    ob.keyframe_insert('hide_render', frame=f)
                    ob.keyframe_insert('hide_viewport', frame=f)
            XA_['body'].hide_render = bool(shw) and not (shw[0] - 1e-6 <= u <= shw[1] + 1e-6)
            XA_['body'].keyframe_insert('hide_render', frame=f)
        if H:
            pulse = 1 + 0.18 * u
            H['body'].data.bevel_depth = H['r'] * pulse
            H['body'].data.keyframe_insert('bevel_depth', frame=f)
            for c in H['caps']:
                c.scale = (pulse,) * 3
                c.keyframe_insert('scale', frame=f)

    for ad in [o.animation_data for o in bpy.data.objects if o.animation_data] + \
              [c.animation_data for c in bpy.data.curves if c.animation_data]:
        if ad and ad.action:
            for fc in action_fcurves(ad.action):
                for kp in fc.keyframe_points:
                    kp.interpolation = 'CONSTANT' if fc.data_path.startswith('hide') else 'LINEAR'

    # ---- render
    outdir = args['out']
    fdir = os.path.join(outdir, '_frames_' + key)
    shutil.rmtree(fdir, ignore_errors=True)
    os.makedirs(fdir, exist_ok=True)
    sc = bpy.context.scene
    t_r = time.time()
    for i in frames:
        sc.frame_set(i + 1)
        sc.render.filepath = os.path.join(fdir, f'f{i:03d}.png')
        bpy.ops.render.render(write_still=True)
    t_render = time.time() - t_r
    if args.get('save_blend'):
        bpy.ops.wm.save_as_mainfile(filepath=args['save_blend'], compress=True)
    result = dict(key=key, render_s=round(t_render, 2))
    if args.get('preview'):
        result['frames_dir'] = fdir
    else:
        gif = os.path.join(outdir, key + '.gif')
        hold = spec.get('hold', [0.30, 0.30])
        delays = []
        for i in range(n):
            d = spec.get('delay', 1 / 12)
            if i == 0:
                d = hold[0]
            elif i == n // 2:
                d = hold[1]
            d = spec.get('hold_at', {}).get(str(i), d)  # additive: {"frame index": seconds} per-frame delay override
            delays.append(f'{d:.3f}')
        cmd = [GIFTOOL, 'gif', gif, ','.join(delays)] + [os.path.join(fdir, f'f{i:03d}.png') for i in range(n)]
        subprocess.run(cmd, check=True)
        if not args.get('keep_frames'):
            shutil.rmtree(fdir, ignore_errors=True)
        result['gif'] = gif
        result['bytes'] = os.path.getsize(gif)
    result['total_s'] = round(time.time() - t0, 2)
    print('[gifrig] RESULT ' + json.dumps(result))
    return result

def action_fcurves(action):
    """Blender 4.4+ layered actions keep fcurves in channelbags; older ones in action.fcurves."""
    if hasattr(action, 'fcurves') and len(getattr(action, 'fcurves', [])):
        return list(action.fcurves)
    out = []
    for layer in getattr(action, 'layers', []):
        for strip in layer.strips:
            for cb in getattr(strip, 'channelbags', []):
                out += list(cb.fcurves)
    return out

def parse_args():
    argv = sys.argv[sys.argv.index('--') + 1:] if '--' in sys.argv else []
    a = dict(keys=[], out=os.path.join(HERE, 'out'))
    it = iter(argv)
    for x in it:
        if x == '--all':
            a['keys'] += sorted(os.path.splitext(f)[0] for f in os.listdir(MOTIONS) if f.endswith('.json'))
        elif x == '--preview':
            a['preview'] = True
        elif x == '--keep-frames':
            a['keep_frames'] = True
        elif x == '--save-blend':
            a['save_blend'] = next(it)
        elif x == '--out':
            a['out'] = next(it)
        elif x == '--view':
            yw, pt = next(it).split(',')
            a['view'] = {'yaw': float(yw), 'pitch': float(pt)}
        elif x == '--res':
            a['res'] = int(next(it))
        elif x == '--frames':
            a['frames'] = int(next(it))
        else:
            a['keys'].append(x)
    return a

if __name__ == '__main__':
    args = parse_args()
    os.makedirs(args['out'], exist_ok=True)
    res = []
    for k in args['keys']:
        res.append(render_motion(k, args))
    print('[gifrig] SUMMARY ' + json.dumps(res))
