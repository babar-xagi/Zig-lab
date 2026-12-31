# 📓 Zig-Lab mein apna pehla notebook

[🏠 Home](../README.md) · [📘 English guide](user.md) · [🍳 Cookbook](cookbook.md)

Is guide mein hum ek score counter banayenge. Pehli cell mein score set karenge, doosri mein points add karenge aur phir check karenge ke purani value yaad rahi ya nahi.

## 🧰 1. Shuru karne se pehle

- **Linux** par terminal khol lein. **Windows** par WSL2 ke andar Linux terminal use karein. Stateful examples ke liye JupyterLab aur Zig dono usi Linux environment mein chalne chahiye.
- [Git](https://git-scm.com/downloads) aur [uv](https://docs.astral.sh/uv/getting-started/installation/) install kar lein.
- Agar JupyterLab mein **Zig** pehle se available hai, seedha [pehli cell](#score) par chalein.

> [!CAUTION]
> Notebook ka code aapke account ki permissions se chalta hai. Kisi aur ka notebook khol kar **Run All** dabane se pehle code parh lein.

## 💻 2. Terminal mein setup karein

Agar project pehle se download hai to uska folder khol lein. Warna ye do commands chalayein.

```bash
git clone https://github.com/babar-xagi/Zig-lab.git
cd Zig-lab
```

Ab us folder mein ye commands chalayein jahan `pyproject.toml` maujood hai.

```bash
uv sync --frozen
. .venv/bin/activate
export PATH="$(python -c 'import ziglang; print(ziglang.__path__[0])'):$PATH"
python --version
zig version
```

Python **3.15.2** aur Zig **0.17.1** nazar aane chahiye. Ab native kernel build karein aur Jupyter ko batayein ke uski executable file kahan hai.

```bash
(cd zigkernel && zig build && zig-out/bin/zigkernel --check-zig && zig-out/bin/zigkernel --install)
jupyter kernelspec list
python -m jupyterlab
```

Pehli build mein kuch minute lag sakte hain. List mein `zig` nazar aana chahiye. JupyterLab chalte waqt terminal khula rakhein.

<a id="score"></a>

## 🎯 3. Score counter banayein

JupyterLab mein **File → New → Notebook** kholein aur **Zig** select karein. Har block ko alag **Code** cell mein paste karein. **Shift + Enter** se cell chalegi aur cursor agli cell mein chala jayega.

### Cell 1 · Shuru ka score

```zig
var score: i32 = 40;
```

`var` ka matlab hai ke value badal sakti hai. `i32` integer ki type hai. Is cell ka output khaali ho sakta hai.

### Cell 2 · Do points add karein

```zig
score += 2;
score
```

Pehli baar **42** dikhega. Sirf doosri cell dobara chalayein to **44** dikhega. Aakhri line par semicolon nahi lagaya, is liye kernel ne value dikha di.

### Cell 3 · Report banayein

```zig
rt.displayHtmlFmt("<h3>Score: {d}</h3>", .{score});
```

Agar doosri cell do baar chalayi thi to heading mein **Score: 44** aayega. Score badalne ke baad report wali cell dobara chalani hogi.

### Cell 4 · Session ka haal dekhein

```zig
%vars
```

List mein `score` dhoondein. Agar naya experiment shuru karna ho to pehle notebook save karein. Phir alag cell mein `%reset` chalayein. Is se session ki values aur definitions clear ho jayengi.

## 🧭 4. Agar output samajh na aaye

| Masla | Kya karein |
| --- | --- |
| `zig: command not found` | Project folder mein environment activate karein aur upar wali `export PATH` command dobara chalayein. |
| Launcher mein **Zig** nahi hai | Usi terminal mein `jupyter kernelspec list` check karein. Build aur install ka step dobara chalayein. |
| `score` pehchana nahi ja raha | **Zig** select karke Cell 1 pehle chalayein. Kernel restart ke baad purani values nahi rehtin. |
| Score zyada aa gaya | Cell 1 se score dobara 40 karein. Ab Cell 2 sirf ek baar chalayein. |
| Cell ruk nahi rahi | **Kernel → Interrupt Kernel** use karein. Phir `%vars` se check karein ke kaun si values dobara banani hain. |

## 💾 5. Kal dobara kaise shuru karein?

**Ctrl + S** se notebook save karein. File mein code aur dikhne wala output save hota hai. Naye kernel mein values banane ke liye cells upar se neeche chalayein. Naye terminal mein `. .venv/bin/activate` aur `export PATH` wala step dobara karein, phir `python -m jupyterlab` chalayein.

**Agla project** · [Haftay ka budget tracker](cookbook.md#budget) banayein. Is mein aap kharchay jor kar baqi raqam ki HTML report banayenge.
