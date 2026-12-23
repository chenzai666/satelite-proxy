//! Windows ACLs for the directory that stores credentials.
#![cfg(windows)]

use std::ffi::c_void;
use std::io;
use std::mem::{offset_of, size_of};
use std::os::windows::ffi::OsStrExt;
pub(super) use std::os::windows::io::OwnedHandle;
use std::os::windows::io::{AsRawHandle, FromRawHandle};
use std::path::Path;
use std::{ptr, slice};

use windows::core::{PCWSTR, PWSTR};
use windows::Wdk::Foundation::OBJECT_ATTRIBUTES;
use windows::Wdk::Storage::FileSystem::{
    NtCreateFile, FILE_CREATE, FILE_DIRECTORY_FILE, FILE_SYNCHRONOUS_IO_NONALERT,
};
use windows::Win32::Foundation::{
    LocalFree, RtlNtStatusToDosError, ERROR_SUCCESS, HANDLE, HLOCAL, OBJ_CASE_INSENSITIVE,
    OBJ_DONT_REPARSE, UNICODE_STRING,
};
use windows::Win32::Security::Authorization::{GetSecurityInfo, SE_FILE_OBJECT};
use windows::Win32::Security::{
    AddAccessAllowedAceEx, CopySid, CreateWellKnownSid, EqualSid, GetAce, GetLengthSid,
    GetSecurityDescriptorControl, GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor,
    IsValidAcl, IsValidSecurityDescriptor, IsValidSid, MapGenericMask,
    SetSecurityDescriptorControl, SetSecurityDescriptorDacl, SetSecurityDescriptorOwner, TokenUser,
    WinBuiltinAdministratorsSid, WinLocalSystemSid, ACCESS_ALLOWED_ACE, ACE_FLAGS, ACE_HEADER, ACL,
    ACL_REVISION, CONTAINER_INHERIT_ACE, DACL_SECURITY_INFORMATION, GENERIC_MAPPING,
    INHERIT_ONLY_ACE, NO_PROPAGATE_INHERIT_ACE, OBJECT_INHERIT_ACE, OWNER_SECURITY_INFORMATION,
    PSECURITY_DESCRIPTOR, PSID, SECURITY_DESCRIPTOR, SECURITY_MAX_SID_SIZE, SE_DACL_PRESENT,
    SE_DACL_PROTECTED, TOKEN_QUERY, TOKEN_USER, WELL_KNOWN_SID_TYPE,
};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, FileAttributeTagInfo, FileDispositionInfo, GetFileInformationByHandleEx,
    GetVolumeInformationByHandleW, SetFileInformationByHandle, DELETE, FILE_ALL_ACCESS,
    FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_REPARSE_POINT,
    FILE_ATTRIBUTE_TAG_INFO, FILE_DISPOSITION_INFO, FILE_FLAG_BACKUP_SEMANTICS,
    FILE_FLAG_OPEN_REPARSE_POINT, FILE_GENERIC_EXECUTE, FILE_GENERIC_READ, FILE_GENERIC_WRITE,
    FILE_LIST_DIRECTORY, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_MODE, FILE_SHARE_READ,
    FILE_SHARE_WRITE, FILE_TRAVERSE, OPEN_EXISTING, READ_CONTROL, SYNCHRONIZE,
};
use windows::Win32::System::SystemServices::{
    ACCESS_ALLOWED_ACE_TYPE, FILE_PERSISTENT_ACLS, SECURITY_DESCRIPTOR_REVISION,
};
use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows::Win32::System::IO::IO_STATUS_BLOCK;

const SID_WORDS: usize = SECURITY_MAX_SID_SIZE as usize / size_of::<u32>();
const ACE_SID_OFFSET: usize = offset_of!(ACCESS_ALLOWED_ACE, SidStart);
const ACL_WORDS: usize =
    (size_of::<ACL>() + 3 * (ACE_SID_OFFSET + SECURITY_MAX_SID_SIZE as usize)) / size_of::<u32>();
const CHILD_INHERITANCE: ACE_FLAGS = ACE_FLAGS(OBJECT_INHERIT_ACE.0 | CONTAINER_INHERIT_ACE.0);
const SHARE_ALL: FILE_SHARE_MODE =
    FILE_SHARE_MODE(FILE_SHARE_READ.0 | FILE_SHARE_WRITE.0 | FILE_SHARE_DELETE.0);

const FILE_MAPPING: GENERIC_MAPPING = GENERIC_MAPPING {
    GenericRead: FILE_GENERIC_READ.0,
    GenericWrite: FILE_GENERIC_WRITE.0,
    GenericExecute: FILE_GENERIC_EXECUTE.0,
    GenericAll: FILE_ALL_ACCESS.0,
};
const MODIFY_ACCESS: u32 =
    FILE_GENERIC_READ.0 | FILE_GENERIC_WRITE.0 | FILE_GENERIC_EXECUTE.0 | DELETE.0;

/// Creates one directory with its DACL in the creation call. An existing path is an error.
pub(super) fn create_private_dir(path: &Path) -> io::Result<()> {
    let path = std::path::absolute(path)?;
    let (Some(parent), Some(leaf)) = (path.parent(), path.file_name()) else {
        return Err(invalid_path());
    };
    let mut leaf: Vec<_> = leaf.encode_wide().collect();
    // Pass a single component with no stream name or Win32-trimmed suffix.
    if leaf.contains(&0)
        || leaf
            .iter()
            .any(|&unit| [b'/', b'\\', b':'].map(u16::from).contains(&unit))
        || leaf
            .last()
            .is_some_and(|&unit| unit == u16::from(b' ') || unit == u16::from(b'.'))
    {
        return Err(invalid_path());
    }
    let length = u16::try_from(leaf.len() * size_of::<u16>()).map_err(|_| invalid_path())?;
    let name = UNICODE_STRING {
        Length: length,
        MaximumLength: length,
        Buffer: PWSTR(leaf.as_mut_ptr()),
    };
    let parent = open_path(
        &wide_path(parent)?,
        FILE_READ_ATTRIBUTES.0 | FILE_TRAVERSE.0,
        SHARE_ALL,
    )?;
    require_persistent_acls(&parent)?;
    check_directory_type(&parent)?;

    let sids = trusted_sids()?;
    let mut acl_storage = [0u32; ACL_WORDS];
    let acl = acl_storage.as_mut_ptr().cast::<ACL>();
    let mut security_descriptor = SECURITY_DESCRIPTOR::default();
    let descriptor = PSECURITY_DESCRIPTOR(ptr::from_mut(&mut security_descriptor).cast());

    // SAFETY: The aligned ACL storage fits three maximum-size SIDs. The descriptor,
    // owner SID and ACL remain live through NtCreateFile.
    unsafe {
        InitializeAcl(acl, size_of::<[u32; ACL_WORDS]>() as u32, ACL_REVISION)
            .map_err(win32_error)?;
        for sid in &sids {
            AddAccessAllowedAceEx(
                acl,
                ACL_REVISION,
                CHILD_INHERITANCE,
                FILE_ALL_ACCESS.0,
                sid.as_psid(),
            )
            .map_err(win32_error)?;
        }

        InitializeSecurityDescriptor(descriptor, SECURITY_DESCRIPTOR_REVISION)
            .map_err(win32_error)?;
        SetSecurityDescriptorOwner(descriptor, Some(sids[0].as_psid()), false)
            .map_err(win32_error)?;
        SetSecurityDescriptorDacl(descriptor, true, Some(acl), false).map_err(win32_error)?;
        SetSecurityDescriptorControl(descriptor, SE_DACL_PROTECTED, SE_DACL_PROTECTED)
            .map_err(win32_error)?;
    }

    // Resolve a single name relative to the same parent handle whose volume we checked.
    // FILE_CREATE gives us a handle to a new directory or fails if the name is occupied.
    let attributes = OBJECT_ATTRIBUTES {
        Length: size_of::<OBJECT_ATTRIBUTES>() as u32,
        RootDirectory: raw_handle(&parent),
        ObjectName: &name,
        Attributes: OBJ_CASE_INSENSITIVE | OBJ_DONT_REPARSE,
        SecurityDescriptor: descriptor.0.cast(),
        SecurityQualityOfService: ptr::null(),
    };
    let mut directory = HANDLE::default();
    let mut status_block = IO_STATUS_BLOCK::default();
    // SAFETY: The parent handle, name buffer, security descriptor and output buffers
    // stay live for the synchronous call. DELETE is needed for handle-based rollback.
    let status = unsafe {
        NtCreateFile(
            &mut directory,
            READ_CONTROL | FILE_READ_ATTRIBUTES | DELETE | SYNCHRONIZE,
            &attributes,
            &mut status_block,
            None,
            FILE_ATTRIBUTE_NORMAL,
            FILE_SHARE_READ,
            FILE_CREATE,
            FILE_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT,
            None,
            0,
        )
    };
    if status.0 < 0 {
        return Err(io::Error::from_raw_os_error(
            unsafe { RtlNtStatusToDosError(status) } as i32,
        ));
    }
    // SAFETY: A successful NtCreateFile transfers the new directory handle to us.
    let directory = unsafe { OwnedHandle::from_raw_handle(directory.0) };
    if let Err(error) = verify_directory(&directory, &sids) {
        // Only the object just created is eligible for rollback. The filesystem refuses
        // deletion of a nonempty directory. Report rollback failure as a hard error.
        mark_for_deletion(&directory).map_err(|rollback| {
            io::Error::other(format!(
                "private directory verification failed: {error}; rollback failed: {rollback}"
            ))
        })?;
        return Err(error);
    }
    Ok(())
}

/// Checks the directory itself. Callers must secure path resolution and handle any existing children.
pub(super) fn verify_private_dir(path: &Path) -> io::Result<()> {
    let name = wide_path(&std::path::absolute(path)?)?;
    let directory = open_path(&name, READ_CONTROL.0 | FILE_READ_ATTRIBUTES.0, SHARE_ALL)?;
    verify_directory(&directory, &trusted_sids()?)
}

/// Retains the same verified directory handle with delete sharing disabled.
pub(super) fn retain_private_dir(path: &Path) -> io::Result<OwnedHandle> {
    let name = wide_path(&std::path::absolute(path)?)?;
    // FILE_LIST_DIRECTORY requests data access so the handle participates in sharing checks.
    let directory = open_path(
        &name,
        READ_CONTROL.0 | FILE_READ_ATTRIBUTES.0 | FILE_LIST_DIRECTORY.0,
        FILE_SHARE_READ | FILE_SHARE_WRITE,
    )?;
    verify_directory(&directory, &trusted_sids()?)?;
    Ok(directory)
}

fn verify_directory(directory: &OwnedHandle, sids: &[Sid; 3]) -> io::Result<()> {
    require_persistent_acls(directory)?;
    check_directory_type(directory)?;

    let mut owner = PSID::default();
    let mut dacl = ptr::null_mut();
    let mut descriptor = AllocatedDescriptor {
        raw: PSECURITY_DESCRIPTOR::default(),
    };
    let mut control = 0;
    let mut revision = 0;

    // SAFETY: GetSecurityInfo returns owner and DACL pointers into the descriptor
    // buffer, which remains owned by the guard until all checks finish.
    unsafe {
        let status = GetSecurityInfo(
            raw_handle(directory),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            Some(&mut owner),
            None,
            Some(&mut dacl),
            None,
            Some(&mut descriptor.raw),
        );
        if status != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(status.0 as i32));
        }
        if descriptor.raw.0.is_null() || !IsValidSecurityDescriptor(descriptor.raw).as_bool() {
            return Err(rejected("invalid directory security descriptor"));
        }
        GetSecurityDescriptorControl(descriptor.raw, &mut control, &mut revision)
            .map_err(win32_error)?;
        if owner.0.is_null()
            || !IsValidSid(owner).as_bool()
            || !sids
                .iter()
                .any(|sid| EqualSid(owner, sid.as_psid()).is_ok())
        {
            return Err(rejected("untrusted private directory owner"));
        }
        let required_control = SE_DACL_PRESENT.0 | SE_DACL_PROTECTED.0;
        if control & required_control != required_control
            || dacl.is_null()
            || !IsValidAcl(dacl).as_bool()
        {
            return Err(rejected(
                "private directory requires a valid protected DACL",
            ));
        }

        verify_aces(dacl, sids)
    }
}

/// `dacl` must point to a validated ACL that stays live throughout the check.
unsafe fn verify_aces(dacl: *const ACL, sids: &[Sid; 3]) -> io::Result<()> {
    let trusted = sids.each_ref().map(Sid::as_bytes);
    let mut directory_access = 0;
    let mut child_directory_access = 0;
    let mut child_file_access = 0;

    for index in 0..u32::from(unsafe { (*dacl).AceCount }) {
        let mut ace = ptr::null_mut::<c_void>();
        unsafe { GetAce(dacl, index, &mut ace) }.map_err(win32_error)?;
        let header = unsafe { *ace.cast::<ACE_HEADER>() };
        if u32::from(header.AceType) != ACCESS_ALLOWED_ACE_TYPE
            || usize::from(header.AceSize) < size_of::<ACCESS_ALLOWED_ACE>()
        {
            return Err(rejected("unsupported ACE in private directory DACL"));
        }

        // Compare the bounded SID field as bytes. This also rejects malformed SIDs
        // without letting a SID length encoded inside the ACE drive a memory read.
        let sid = unsafe {
            slice::from_raw_parts(
                ace.cast::<u8>().add(ACE_SID_OFFSET),
                usize::from(header.AceSize) - ACE_SID_OFFSET,
            )
        };
        if !trusted.contains(&sid) {
            return Err(rejected(
                "private directory DACL grants access to another principal",
            ));
        }
        if sid != trusted[0] {
            continue;
        }

        // The process user needs usable access even when Administrators is disabled
        // in a filtered UAC token. Combine grants scoped to each kind of object.
        let mut access = unsafe { (*ace.cast::<ACCESS_ALLOWED_ACE>()).Mask };
        unsafe { MapGenericMask(&mut access, &FILE_MAPPING) };
        let flags = u32::from(header.AceFlags);
        if flags & INHERIT_ONLY_ACE.0 == 0 {
            directory_access |= access;
        }
        if flags & NO_PROPAGATE_INHERIT_ACE.0 == 0 {
            if flags & CONTAINER_INHERIT_ACE.0 != 0 {
                child_directory_access |= access;
            }
            if flags & OBJECT_INHERIT_ACE.0 != 0 {
                child_file_access |= access;
            }
        }
    }

    if directory_access & child_directory_access & child_file_access & MODIFY_ACCESS
        != MODIFY_ACCESS
    {
        return Err(rejected(
            "private directory must grant the current user recursive modify access",
        ));
    }
    Ok(())
}

fn open_path(name: &[u16], access: u32, sharing: FILE_SHARE_MODE) -> io::Result<OwnedHandle> {
    // SAFETY: The caller provides a NUL-terminated path. CreateFileW returns an owned handle.
    let handle = unsafe {
        CreateFileW(
            PCWSTR(name.as_ptr()),
            access,
            sharing,
            None,
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
            None,
        )
    }
    .map_err(win32_error)?;
    // SAFETY: CreateFileW returned a valid owned handle, and ownership is transferred only here.
    Ok(unsafe { OwnedHandle::from_raw_handle(handle.0) })
}

fn check_directory_type(directory: &OwnedHandle) -> io::Result<()> {
    let mut info = FILE_ATTRIBUTE_TAG_INFO::default();
    unsafe {
        GetFileInformationByHandleEx(
            raw_handle(directory),
            FileAttributeTagInfo,
            ptr::from_mut(&mut info).cast(),
            size_of::<FILE_ATTRIBUTE_TAG_INFO>() as u32,
        )
    }
    .map_err(win32_error)?;
    if info.FileAttributes & FILE_ATTRIBUTE_DIRECTORY.0 == 0
        || info.FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT.0 != 0
    {
        return Err(rejected("expected a directory without a reparse point"));
    }
    Ok(())
}

fn mark_for_deletion(directory: &OwnedHandle) -> io::Result<()> {
    let disposition = FILE_DISPOSITION_INFO { DeleteFile: true };
    // SAFETY: The directory handle has DELETE access and the input buffer is a FILE_DISPOSITION_INFO.
    unsafe {
        SetFileInformationByHandle(
            raw_handle(directory),
            FileDispositionInfo,
            ptr::from_ref(&disposition).cast(),
            size_of::<FILE_DISPOSITION_INFO>() as u32,
        )
    }
    .map_err(win32_error)
}

fn require_persistent_acls(directory: &OwnedHandle) -> io::Result<()> {
    let mut flags = 0;
    unsafe {
        GetVolumeInformationByHandleW(
            raw_handle(directory),
            None,
            None,
            None,
            Some(&mut flags),
            None,
        )
    }
    .map_err(win32_error)?;
    if flags & FILE_PERSISTENT_ACLS == 0 {
        return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "volume does not support persistent ACLs",
        ));
    }
    Ok(())
}

fn wide_path(path: &Path) -> io::Result<Vec<u16>> {
    let mut name: Vec<_> = path.as_os_str().encode_wide().collect();
    if name.is_empty() || name.contains(&0) {
        return Err(invalid_path());
    }
    name.push(0);
    Ok(name)
}

fn trusted_sids() -> io::Result<[Sid; 3]> {
    Ok([
        Sid::current_user()?,
        Sid::well_known(WinBuiltinAdministratorsSid)?,
        Sid::well_known(WinLocalSystemSid)?,
    ])
}

struct Sid([u32; SID_WORDS]);

impl Sid {
    fn current_user() -> io::Result<Self> {
        #[repr(C)]
        struct TokenUserBuffer {
            user: TOKEN_USER,
            sid_storage: [u32; SID_WORDS],
        }

        let mut token = HANDLE::default();
        unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) }
            .map_err(win32_error)?;
        // SAFETY: OpenProcessToken succeeded and transferred a valid token handle.
        let token = unsafe { OwnedHandle::from_raw_handle(token.0) };
        let mut info = TokenUserBuffer {
            user: TOKEN_USER::default(),
            sid_storage: [0; SID_WORDS],
        };
        let mut written = 0;
        let mut sid = Self([0; SID_WORDS]);
        // SAFETY: The output buffer is aligned for TOKEN_USER and has space for the
        // maximum SID. CopySid consumes its in-buffer SID before the buffer goes away.
        unsafe {
            GetTokenInformation(
                raw_handle(&token),
                TokenUser,
                Some(ptr::from_mut(&mut info).cast()),
                size_of::<TokenUserBuffer>() as u32,
                &mut written,
            )
            .map_err(win32_error)?;
            CopySid(
                SECURITY_MAX_SID_SIZE,
                PSID(sid.0.as_mut_ptr().cast()),
                info.user.User.Sid,
            )
            .map_err(win32_error)?;
        }
        Ok(sid)
    }

    fn well_known(kind: WELL_KNOWN_SID_TYPE) -> io::Result<Self> {
        let mut sid = Self([0; SID_WORDS]);
        let mut length = SECURITY_MAX_SID_SIZE;
        unsafe {
            CreateWellKnownSid(
                kind,
                None,
                Some(PSID(sid.0.as_mut_ptr().cast())),
                &mut length,
            )
        }
        .map_err(win32_error)?;
        Ok(sid)
    }

    fn as_psid(&self) -> PSID {
        PSID(self.0.as_ptr().cast_mut().cast())
    }

    fn as_bytes(&self) -> &[u8] {
        // SAFETY: Both constructors fill this aligned buffer with a valid SID.
        unsafe {
            slice::from_raw_parts(
                self.0.as_ptr().cast(),
                GetLengthSid(self.as_psid()) as usize,
            )
        }
    }
}

fn raw_handle(handle: &OwnedHandle) -> HANDLE {
    HANDLE(handle.as_raw_handle())
}

struct AllocatedDescriptor {
    raw: PSECURITY_DESCRIPTOR,
}

impl Drop for AllocatedDescriptor {
    fn drop(&mut self) {
        if !self.raw.0.is_null() {
            let _ = unsafe { LocalFree(Some(HLOCAL(self.raw.0))) };
        }
    }
}

fn win32_error(error: windows::core::Error) -> io::Error {
    let code = error.code().0 as u32;
    // Win32 APIs are wrapped as HRESULTs. Preserve OS codes such as ERROR_ALREADY_EXISTS.
    if code & 0xffff_0000 == 0x8007_0000 {
        io::Error::from_raw_os_error((code & 0xffff) as i32)
    } else {
        io::Error::other(error)
    }
}

fn rejected(reason: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::PermissionDenied, reason)
}

fn invalid_path() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "invalid private directory path",
    )
}
