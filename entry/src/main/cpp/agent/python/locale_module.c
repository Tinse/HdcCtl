/* CPython PSF-2.0, see CPython-LICENSE.txt.
 * Recompile the upstream _locale without GNU libintl. Pure Python gettext
 * remains available; this avoids an unnecessary statically linked LGPL lib.
 */
#define Py_BUILD_CORE_MODULE 1
#include <Python.h>
#undef HAVE_LIBINTL_H
#include "vendor/modules/_localemodule.c"
