import sys, numpy as np, onnx, torch, onnxruntime as ort, coremltools as ct
from onnx2torch import convert
src, dst = sys.argv[1], sys.argv[2]
m = onnx.load(src)
print("inputs", [(i.name, [d.dim_value for d in i.type.tensor_type.shape.dim]) for i in m.graph.input])
print("outputs", [(o.name, [d.dim_value for d in o.type.tensor_type.shape.dim]) for o in m.graph.output])
print("first ops", [n.op_type for n in m.graph.node[:6]])
tm = convert(m).eval()
x = (np.random.rand(1, 3, 112, 112) * 255).astype(np.float32)
ref = ort.InferenceSession(src).run(None, {m.graph.input[0].name: x})[0]
with torch.no_grad():
    t = tm(torch.from_numpy(x)).numpy()
print("torch vs onnx max diff", float(np.abs(t - ref).max()), "norm", float(np.linalg.norm(ref)))
traced = torch.jit.trace(tm, torch.from_numpy(x))
ml = ct.convert(traced, inputs=[ct.TensorType(name="face", shape=(1, 3, 112, 112))],
                outputs=[ct.TensorType(name="embedding")], minimum_deployment_target=ct.target.macOS13,
                compute_precision=ct.precision.FLOAT32)
ml.short_description = "SFace face recognition (OpenCV Zoo, Apache-2.0). Input: aligned 112x112 RGB, 0-255, NCHW."
ml.license = "Apache-2.0"
ml.save(dst)
out = ml.predict({"face": x})["embedding"]
cos = float((out.ravel() @ ref.ravel()) / (np.linalg.norm(out) * np.linalg.norm(ref)))
print("coreml vs onnx max diff", float(np.abs(out - ref).max()), "cos", cos, "shape", out.shape)
