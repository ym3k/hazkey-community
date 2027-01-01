# Emacsクライアント (hazkey.el) をインストールする
# site-lispのサブディレクトリは、Emacsのsubdirs.elによりload-pathへ自動で追加される
set(HAZKEY_EMACS_LISP_DIR "${CMAKE_INSTALL_DATADIR}/emacs/site-lisp/hazkey-community"
    CACHE STRING "Directory to install the Emacs client to")

install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/hazkey.el
        DESTINATION ${HAZKEY_EMACS_LISP_DIR})
