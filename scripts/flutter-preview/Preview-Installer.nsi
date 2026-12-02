Unicode true
RequestExecutionLevel user
SetCompressor /SOLID lzma
CRCCheck force

!include "MUI2.nsh"
!include "FileFunc.nsh"
!include "x64.nsh"
!include "${PAYLOAD_INCLUDE}"

!define PRODUCT_NAME "Satelite Flutter Preview"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\SateliteFlutterPreview"
!define SHORTCUT "$SMPROGRAMS\Satelite Flutter Preview.lnk"

Name "${PRODUCT_NAME}"
OutFile "${SETUP_EXE}"
InstallDir "$LOCALAPPDATA\Satelite Flutter Preview"
InstallDirRegKey HKCU "${UNINSTALL_KEY}" "InstallLocation"
VIProductVersion "${PRODUCT_VERSION}.0"
VIAddVersionKey /LANG=2052 "ProductName" "${PRODUCT_NAME}"
VIAddVersionKey /LANG=2052 "CompanyName" "Satelite"
VIAddVersionKey /LANG=2052 "FileDescription" "Satelite Flutter 预览版安装程序"
VIAddVersionKey /LANG=2052 "FileVersion" "${PRODUCT_VERSION}"
VIAddVersionKey /LANG=2052 "ProductVersion" "${PRODUCT_VERSION}"
VIAddVersionKey /LANG=2052 "LegalCopyright" "Satelite"

!define MUI_ICON "${PRODUCT_ICON}"
!define MUI_UNICON "${PRODUCT_ICON}"
!insertmacro MUI_PAGE_WELCOME
!define MUI_PAGE_CUSTOMFUNCTION_LEAVE DirectoryLeave
!insertmacro MUI_PAGE_DIRECTORY
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_RUN "$INSTDIR\satelite_flutter.exe"
!define MUI_FINISHPAGE_RUN_TEXT "立即启动 ${PRODUCT_NAME}"
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "SimpChinese"

Var RegisteredRoot
Var ShortcutState

!macro ManagedPathChecks Prefix
Function ${Prefix}UnsafePath
  SetErrorLevel 3
  IfSilent +2
    MessageBox MB_OK|MB_ICONSTOP "安装位置有冲突，或程序文件正在使用。请从托盘退出 Satelite Flutter Preview，再重试。"
  Quit
FunctionEnd

Function ${Prefix}LockSetup
  ; Keep the non-inheritable mutex handle until this process exits.
  System::Call 'kernel32::CreateMutexW(p 0, i 0, w "Local\SateliteFlutterPreview.Setup") p.r1 ?e'
  Pop $2
  StrCmp $1 0 setup_locked
  StrCmp $2 183 setup_locked
  Return
setup_locked:
  Call ${Prefix}UnsafePath
FunctionEnd

; Check every existing directory from the target back to its root. Never write
; or delete through a junction, a symbolic link, or another reparse point.
Function ${Prefix}CheckDirectory
  Pop $0
directory_loop:
  System::Call 'kernel32::GetFileAttributesW(w r0) i.r1 ?e'
  Pop $2
  IntCmpU $1 0xFFFFFFFF directory_missing
  IntOp $1 $1 & 0x410
  IntCmp $1 0x10 directory_parent directory_fail directory_fail
directory_missing:
  StrCmp $2 2 directory_parent
  StrCmp $2 3 directory_parent directory_fail
directory_parent:
  ${GetParent} "$0" $1
  StrCmp $1 "" directory_done
  StrCmp $1 $0 directory_done
  StrCpy $0 $1
  Goto directory_loop
directory_fail:
  Call ${Prefix}UnsafePath
directory_done:
FunctionEnd

; A mapped Windows image refuses write access. Probe both write and delete
; access to each owned file before making changes, including all bundled cores.
; This scopes the check to this installation regardless of PID or process name.
Function ${Prefix}CheckFile
  Pop $0
  System::Call 'kernel32::GetFileAttributesW(w r0) i.r1 ?e'
  Pop $2
  IntCmpU $1 0xFFFFFFFF file_missing
  StrCmp $RegisteredRoot "" file_fail
  IntOp $1 $1 & 0x410
  IntCmp $1 0 file_open file_fail file_fail
file_open:
  System::Call 'kernel32::CreateFileW(w r0, i 0x40010000, i 7, p 0, i 3, i 0, p 0) p.r1'
  ; The pinned NSIS stub is x86 Unicode. Compare INVALID_HANDLE_VALUE as a
  ; 32-bit value regardless of the System plugin's pointer string format.
  IntCmpU $1 0xFFFFFFFF file_fail
  System::Call 'kernel32::CloseHandle(p r1)'
  Return
file_missing:
  StrCmp $2 2 file_done
  StrCmp $2 3 file_done
file_fail:
  Call ${Prefix}UnsafePath
file_done:
FunctionEnd

; 0 = absent, 1 = owned, 2 = foreign or unreadable. Read the raw Shell Link
; target via IPersistFile and IShellLinkW without resolving or launching it.
Function ${Prefix}InspectShortcut
  Push "$SMPROGRAMS"
  Call ${Prefix}CheckDirectory
  StrCpy $ShortcutState 2
  System::Call 'kernel32::GetFileAttributesW(w "${SHORTCUT}") i.r1 ?e'
  Pop $2
  IntCmpU $1 0xFFFFFFFF shortcut_missing
  StrCmp $RegisteredRoot "" shortcut_done
  IntOp $1 $1 & 0x410
  IntCmp $1 0 0 shortcut_done shortcut_done
  System::Call 'ole32::CoInitialize(p 0) i.r2'
  IntCmp $2 0 0 shortcut_done 0
  System::Call 'ole32::CoCreateInstance(g "{00021401-0000-0000-C000-000000000046}", p 0, i 1, g "{000214F9-0000-0000-C000-000000000046}", *p.r3) i.r5'
  StrCmp $5 0 0 shortcut_uninit
  System::Call '$3->0(g "{0000010B-0000-0000-C000-000000000046}", *p.r4) i.r5'
  StrCmp $5 0 0 shortcut_release_link
  System::Call '$4->5(w "${SHORTCUT}", i 0) i.r5'
  StrCmp $5 0 0 shortcut_release_file
  System::Call '$3->3(w .r6, i ${NSIS_MAX_STRLEN}, p 0, i 4) i.r5'
  StrCmp $5 0 0 shortcut_release_file
  StrCmp $6 "$INSTDIR\satelite_flutter.exe" 0 shortcut_release_file
  StrCpy $ShortcutState 1
shortcut_release_file:
  System::Call '$4->2()'
shortcut_release_link:
  System::Call '$3->2()'
shortcut_uninit:
  System::Call 'ole32::CoUninitialize()'
  StrCmp $ShortcutState 1 0 shortcut_done
  Push "${SHORTCUT}"
  Call ${Prefix}CheckFile
  Return
shortcut_missing:
  StrCmp $2 2 shortcut_absent
  StrCmp $2 3 shortcut_absent shortcut_done
shortcut_absent:
  StrCpy $ShortcutState 0
shortcut_done:
FunctionEnd
!macroend

!insertmacro ManagedPathChecks ""
!insertmacro ManagedPathChecks "un."

Function .onInit
  ${IfNot} ${RunningX64}
    SetErrorLevel 2
    IfSilent +2
      MessageBox MB_OK|MB_ICONSTOP "此安装包需要支持 x64 应用的 64 位 Windows。"
    Quit
  ${EndIf}
  Call LockSetup
  SetRegView 64
  SetShellVarContext current
  ReadRegStr $RegisteredRoot HKCU "${UNINSTALL_KEY}" "InstallLocation"
  StrCmp $RegisteredRoot "" init_done
  StrCmp $RegisteredRoot $INSTDIR init_done
  Call UnsafePath
init_done:
FunctionEnd

Function DirectoryLeave
  StrCmp $RegisteredRoot "" dir_ok
  StrCmp $RegisteredRoot $INSTDIR dir_ok
  IfSilent +2
    MessageBox MB_OK|MB_ICONINFORMATION "当前版本已安装在：$\r$\n$RegisteredRoot$\r$\n$\r$\n升级安装将继续使用原目录；如需更换安装位置，请先在系统设置中卸载旧版（卸载会保留 preview-data 用户数据）。"
  StrCpy $INSTDIR $RegisteredRoot
  Abort
dir_ok:
FunctionEnd

Function un.onInit
  Call un.LockSetup
  SetRegView 64
  SetShellVarContext current
  ReadRegStr $RegisteredRoot HKCU "${UNINSTALL_KEY}" "InstallLocation"
  StrCmp $RegisteredRoot "" uninstall_wrong_root
  StrCmp $RegisteredRoot $INSTDIR uninstall_init_done
uninstall_wrong_root:
  Call un.UnsafePath
uninstall_init_done:
FunctionEnd

Section "安装"
  !insertmacro CheckPayload ""
  Push "$INSTDIR\Uninstall.exe"
  Call CheckFile
  Call InspectShortcut
  StrCmp $ShortcutState 2 0 +2
    Call UnsafePath

  ClearErrors
  SetOutPath "$INSTDIR"
  IfErrors setup_failed
  ; Record ownership before extraction so an interrupted setup can be retried.
  WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  IfErrors setup_failed
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  IfErrors setup_failed
  !insertmacro InstallPayload
  SetOutPath "$INSTDIR"
  IfErrors setup_failed
  CreateShortcut "${SHORTCUT}" "$INSTDIR\satelite_flutter.exe" "" "$INSTDIR\satelite_flutter.exe" 0
  IfErrors setup_failed

  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "${PRODUCT_NAME}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${PRODUCT_VERSION}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "Satelite"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\satelite_flutter.exe,0"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "${UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
  IfErrors setup_failed
  Goto setup_done
setup_failed:
  SetErrorLevel 2
  IfSilent +2
    MessageBox MB_OK|MB_ICONSTOP "写入安装文件或注册信息失败。请检查安装目录权限和可用空间后重试。"
  Quit
setup_done:
SectionEnd

Section "Uninstall"
  !insertmacro CheckPayload "un."
  Push "$INSTDIR\Uninstall.exe"
  Call un.CheckFile
  Call un.InspectShortcut

  ; Move the current directory off the installation before removing empty dirs.
  SetOutPath "$TEMP"
  ClearErrors
  !insertmacro UninstallPayload
  StrCmp $ShortcutState 1 0 shortcut_skipped
    Delete "${SHORTCUT}"
    IfErrors uninstall_failed
shortcut_skipped:
  ClearErrors
  ReadRegStr $0 HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "SateliteFlutterPreview"
  StrCmp $0 '"$INSTDIR\satelite_flutter.exe"' 0 launch_item_skipped
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "SateliteFlutterPreview"
    IfErrors uninstall_failed
launch_item_skipped:
  ClearErrors
  Delete "$INSTDIR\Uninstall.exe"
  IfErrors uninstall_failed
  DeleteRegKey HKCU "${UNINSTALL_KEY}"
  IfErrors uninstall_failed
  ; Empty directories only. preview-data and all extra files remain in place.
  RMDir "$INSTDIR"
  Goto uninstall_done
uninstall_failed:
  SetErrorLevel 2
  IfSilent +2
    MessageBox MB_OK|MB_ICONSTOP "部分安装文件无法删除。请关闭使用这些文件的程序后重试。"
  Quit
uninstall_done:
SectionEnd
