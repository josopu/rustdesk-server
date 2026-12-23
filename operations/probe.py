from pathlib import Path
import runpy
import sys
sys.path.insert(0, str(Path(__file__).parent / 'packages'))
runpy.run_path(str(Path(__file__).with_name('smoke.py')), run_name='__main__')
