// See SevenZip.h. GNU LGPL 2.1 or later.
// This code may not be used to develop a RAR (WinRAR) compatible archiver.

#include "StdAfx.h"

#include <sys/stat.h>
#include <wchar.h>
#include <string>
#include <utility>
#include <vector>

#include "../../../../C/7zVersion.h"
#include "../../../Common/MyWindows.h"
#include "../../../Common/MyInitGuid.h"
#include "../../../Common/MyCom.h"
#include "../../../Common/UTFConvert.h"
#include "../../../Windows/PropVariant.h"
#include "../../../Windows/TimeUtils.h"
#include "../../Archive/IArchive.h"
#include "../../ICoder.h"
#include "../../IPassword.h"

#include "SevenZip.h"

using namespace NWindows;

// Normally defined in DllExports2.cpp, which we leave out.
Z7_DEFINE_GUID(CLSID_CArchiveHandler, k_7zip_GUID_Data1, k_7zip_GUID_Data2, k_7zip_GUID_Data3_Common,
    0x10, 0x00, 0x00, 0x01, 0x10, 0x00, 0x00, 0x00);

STDAPI CreateArchiver(const GUID *clsid, const GUID *iid, void **outObject);

static const size_t kMaxLinkTarget = 4096;
static const HRESULT kStop = E_ABORT;

static std::string ToUtf8(const wchar_t *text)
{
  AString out;
  ConvertUnicodeToUTF8(UString(text), out);
  return std::string(out.Ptr());
}

static HRESULT GivePassword(const w7z_callbacks &cb, bool &asked, BSTR *password)
{
  *password = NULL;
  asked = true;
  const char *text = cb.password(cb.context);
  if (!text)
    return kStop;
  UString_Wipe wide;
  ConvertUTF8ToUnicode(AString(text), wide);
  return StringToBstr(wide, password);
}


Z7_CLASS_IMP_COM_1(CInStream, IInStream)
  Z7_IFACE_COM7_IMP(ISequentialInStream)
public:
  w7z_callbacks Cb;
};

Z7_COM7F_IMF(CInStream::Read(void *data, UInt32 size, UInt32 *processed))
{
  if (processed)
    *processed = 0;
  if (size == 0)
    return S_OK;
  const int64_t count = Cb.read(Cb.context, data, size);
  if (count < 0)
    return kStop;
  if (processed)
    *processed = (UInt32)count;
  return S_OK;
}

Z7_COM7F_IMF(CInStream::Seek(Int64 offset, UInt32 origin, UInt64 *position))
{
  const int64_t result = Cb.seek(Cb.context, offset, (int)origin);
  if (result < 0)
    return HRESULT_WIN32_ERROR_NEGATIVE_SEEK;
  if (position)
    *position = (UInt64)result;
  return S_OK;
}


Z7_CLASS_IMP_COM_2(COpenCallback, IArchiveOpenCallback, ICryptoGetTextPassword)
public:
  w7z_callbacks Cb;
  bool Asked;
};

Z7_COM7F_IMF(COpenCallback::SetTotal(const UInt64 *, const UInt64 *)) { return S_OK; }
Z7_COM7F_IMF(COpenCallback::SetCompleted(const UInt64 *, const UInt64 *))
{
  return Cb.should_stop(Cb.context) ? kStop : S_OK;
}
Z7_COM7F_IMF(COpenCallback::CryptoGetTextPassword(BSTR *password)) { return GivePassword(Cb, Asked, password); }


// One entry's properties, and the memory they point to.
struct CEntry
{
  w7z_entry Entry;
  bool LinkIsData;    // 7z and RAR4 store a symlink's target as the file's contents
  std::string Path;
  std::string Link;
  enum EResult { kOk, kIgnore, kBad };

  EResult Read(IInArchive *archive, UInt32 index);
};

static bool GetBool(IInArchive *archive, UInt32 index, PROPID id)
{
  NCOM::CPropVariant prop;
  return archive->GetProperty(index, id, &prop) == S_OK && prop.vt == VT_BOOL && prop.boolVal != VARIANT_FALSE;
}

static bool GetText(IInArchive *archive, UInt32 index, PROPID id, std::string &text)
{
  NCOM::CPropVariant prop;
  if (archive->GetProperty(index, id, &prop) != S_OK || prop.vt != VT_BSTR || !prop.bstrVal)
    return false;
  text = ToUtf8(prop.bstrVal);
  return true;
}

CEntry::EResult CEntry::Read(IInArchive *archive, UInt32 index)
{
  memset(&Entry, 0, sizeof(Entry));
  LinkIsData = false;
  Path.clear();
  Link.clear();
  // Windows alternate streams, and 7z's "delete this file" markers.
  if (GetBool(archive, index, kpidIsAltStream) || GetBool(archive, index, kpidIsAnti))
    return kIgnore;
  if (!GetText(archive, index, kpidPath, Path) || Path.empty())
    return kBad;
  Entry.index = index;
  Entry.path = Path.c_str();
  Entry.is_directory = GetBool(archive, index, kpidIsDir);
  Entry.is_encrypted = GetBool(archive, index, kpidEncrypted);

  Entry.size = -1;
  {
    NCOM::CPropVariant prop;
    if (archive->GetProperty(index, kpidSize, &prop) == S_OK)
    {
      if (prop.vt == VT_UI8 && prop.uhVal.QuadPart <= (UInt64)INT64_MAX)
        Entry.size = (int64_t)prop.uhVal.QuadPart;
      else if (prop.vt == VT_UI4)
        Entry.size = prop.ulVal;
    }
  }
  Entry.modified = INT64_MIN;
  {
    NCOM::CPropVariant prop;
    if (archive->GetProperty(index, kpidMTime, &prop) == S_OK && prop.vt == VT_FILETIME)
      Entry.modified = NTime::FileTime_To_UnixTime64(prop.filetime);
  }
  UInt32 mode = 0;
  {
    NCOM::CPropVariant prop;
    if (archive->GetProperty(index, kpidPosixAttrib, &prop) == S_OK && prop.vt == VT_UI4)
      mode = prop.ulVal;
    else
    {
      prop.Clear();
      // 0x8000 means the upper half holds the Unix mode.
      if (archive->GetProperty(index, kpidAttrib, &prop) == S_OK && prop.vt == VT_UI4 && (prop.ulVal & 0x8000))
        mode = prop.ulVal >> 16;
    }
  }
  Entry.mode = mode & 07777;
  const UInt32 type = mode & S_IFMT;
  Entry.is_special = type == S_IFIFO || type == S_IFCHR || type == S_IFBLK || type == S_IFSOCK;

  if (GetText(archive, index, kpidSymLink, Link))
    Entry.symlink = Link.c_str();
  else if (GetText(archive, index, kpidHardLink, Link))
    Entry.hardlink = Link.c_str();
  else if (type == S_IFLNK && !Entry.is_directory)
    LinkIsData = true;
  return kOk;
}


class CExtractCallback;

Z7_CLASS_IMP_COM_1(COutStream, ISequentialOutStream)
public:
  CExtractCallback *Owner;
};


class CExtractCallback Z7_final:
  public IArchiveExtractCallback,
  public IArchiveExtractCallbackMessage2,
  public ICryptoGetTextPassword,
  public CMyUnknownImp
{
  Z7_COM_QI_BEGIN2(IArchiveExtractCallback)
  Z7_COM_QI_ENTRY(IArchiveExtractCallbackMessage2)
  Z7_COM_QI_ENTRY(ICryptoGetTextPassword)
  Z7_COM_QI_END
  Z7_COM_ADDREF_RELEASE

  Z7_IFACE_COM7_IMP(IProgress)
  Z7_IFACE_COM7_IMP(IArchiveExtractCallback)
  Z7_IFACE_COM7_IMP(IArchiveExtractCallbackMessage2)
  Z7_IFACE_COM7_IMP(ICryptoGetTextPassword)

  enum EState { kIdle, kWriting, kCollectingLink };
  EState _state;
  bool _encrypted;
  CEntry _entry;

  HRESULT Fail(Int32 result);

public:
  w7z_callbacks Cb;
  IInArchive *Archive;
  UInt32 First;
  UInt32 Current;
  Int32 Result;       // the first result that wasn't kOK
  w7z_failure Failure;

  CExtractCallback(): _state(kIdle), _encrypted(false), Archive(NULL), First(0), Current(0), Result(0)
  {
    memset(&_entry.Entry, 0, sizeof(_entry.Entry));
    memset(&Failure, 0, sizeof(Failure));
  }

  HRESULT Write(const void *data, UInt32 size);
  w7z_failure Describe() const
  {
    w7z_failure f;
    // Entries before First are only decoded to get past them.
    f.index = Current < First ? First : Current;
    f.had_begun = _state == kWriting;
    f.encrypted = _encrypted;
    return f;
  }
};

Z7_COM7F_IMF(COutStream::Write(const void *data, UInt32 size, UInt32 *processed))
{
  const HRESULT result = Owner->Write(data, size);
  if (processed)
    *processed = result == S_OK ? size : 0;
  return result;
}

HRESULT CExtractCallback::Fail(Int32 result)
{
  if (Result == NArchive::NExtract::NOperationResult::kOK)
  {
    Result = result;
    Failure = Describe();
  }
  return kStop;
}

Z7_COM7F_IMF(CExtractCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CExtractCallback::SetCompleted(const UInt64 *))
{
  return Cb.should_stop(Cb.context) ? kStop : S_OK;
}

Z7_COM7F_IMF(CExtractCallback::GetStream(UInt32 index, ISequentialOutStream **stream, Int32 askMode))
{
  *stream = NULL;
  _state = kIdle;
  Current = index;
  _encrypted = GetBool(Archive, index, kpidEncrypted);
  // Skipped, or already known to be damaged: the result follows either way.
  if (askMode != NArchive::NExtract::NAskMode::kExtract)
    return S_OK;
  switch (_entry.Read(Archive, index))
  {
    case CEntry::kIgnore: return S_OK;
    case CEntry::kBad: return Fail(NArchive::NExtract::NOperationResult::kHeadersError);
    case CEntry::kOk: break;
  }
  // The sink wants to know a link's target, so read that first.
  if (_entry.LinkIsData)
    _state = kCollectingLink;

  if (_state != kCollectingLink)
  {
    int wantsData = 0;
    if (Cb.begin(Cb.context, &_entry.Entry, &wantsData) != 0)
      return kStop;
    if (!wantsData)
      return S_OK;
    _state = kWriting;
  }
  COutStream *spec = new COutStream;
  CMyComPtr<ISequentialOutStream> out = spec;
  spec->Owner = this;
  *stream = out.Detach();
  return S_OK;
}

HRESULT CExtractCallback::Write(const void *data, UInt32 size)
{
  if (size == 0)
    return S_OK;
  if (_state == kWriting)
    return Cb.write(Cb.context, data, size) == 0 ? S_OK : kStop;
  if (_state == kCollectingLink)
  {
    // A wrong password makes garbage, so this isn't always the archive's fault.
    if (_entry.Link.size() + size > kMaxLinkTarget)
      return Fail(NArchive::NExtract::NOperationResult::kDataError);
    _entry.Link.append((const char *)data, size);
  }
  return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::PrepareOperation(Int32)) { return S_OK; }

Z7_COM7F_IMF(CExtractCallback::SetOperationResult(Int32 result))
{
  if (result != NArchive::NExtract::NOperationResult::kOK)
    return Fail(result);
  const EState state = _state;
  _state = kIdle;
  if (state == kWriting)
    return Cb.finish(Cb.context) == 0 ? S_OK : kStop;
  if (state == kCollectingLink)
  {
    _entry.Entry.symlink = _entry.Link.c_str();
    int wantsData = 0;
    return Cb.begin(Cb.context, &_entry.Entry, &wantsData) == 0 ? S_OK : kStop;
  }
  return S_OK;
}

Z7_COM7F_IMF(CExtractCallback::ReportExtractResult(UInt32, UInt32, Int32 result))
{
  // Reported after every file in the block has passed its own check, so
  // leftover data is harmless and the password can't be the problem.
  if (result == NArchive::NExtract::NOperationResult::kOK || result == NArchive::NExtract::NOperationResult::kDataAfterEnd)
    return S_OK;
  _encrypted = false;
  return Fail(result);
}

Z7_COM7F_IMF(CExtractCallback::CryptoGetTextPassword(BSTR *password))
{
  bool asked;
  _encrypted = true;
  return GivePassword(Cb, asked, password);
}


static HRESULT SetProperties(IUnknown *handler, const std::vector<std::pair<const wchar_t *, NCOM::CPropVariant>> &list)
{
  CMyComPtr<ISetProperties> target;
  handler->QueryInterface(IID_ISetProperties, (void **)&target);
  if (!target)
    return E_NOTIMPL;
  // All in one call: each call makes 7-Zip forget the previous one.
  std::vector<const wchar_t *> names;
  std::vector<NCOM::CPropVariant> values;
  for (const auto &item : list)
  {
    names.push_back(item.first);
    values.push_back(item.second);
  }
  return target->SetProperties(names.data(), values.data(), (UInt32)list.size());
}

struct w7z_archive
{
  CMyComPtr<IInArchive> Handler;
  w7z_callbacks Cb;
  UInt32 Count;
  CEntry Described;
};

static int StatusFromHResult(HRESULT result)
{
  switch (result)
  {
    case S_OK: return W7Z_OK;
    case S_FALSE: return W7Z_NOT_ARCHIVE;
    case E_ABORT: return W7Z_STOPPED;
    case E_OUTOFMEMORY: return W7Z_NO_MEMORY;
    case E_NOTIMPL: return W7Z_UNSUPPORTED;
    default: return W7Z_DAMAGED;
  }
}

static int StatusFromFlags(UInt32 flags, bool askedForPassword)
{
  if (flags & kpv_ErrorFlags_EncryptedHeadersError)
    return W7Z_WRONG_PASSWORD;
  if (flags & (kpv_ErrorFlags_UnsupportedMethod | kpv_ErrorFlags_UnsupportedFeature))
    return W7Z_UNSUPPORTED;
  if (flags & kpv_ErrorFlags_IsNotArc)
    return W7Z_NOT_ARCHIVE;
  // Anything after the end is harmless; everything else means something is missing.
  if (flags & ~(UInt32)(kpv_ErrorFlags_DataAfterEnd | kpv_ErrorFlags_UnconfirmedStart))
    return askedForPassword ? W7Z_NOT_ARCHIVE : W7Z_DAMAGED;
  return W7Z_OK;
}

extern "C" w7z_archive *w7z_open(int format, const w7z_callbacks *callbacks, int *status)
{
  *status = W7Z_DAMAGED;
  try
  {
    const Byte id = format == W7Z_FORMAT_7Z ? 7 : format == W7Z_FORMAT_RAR4 ? 3 : 0xCC;
    const GUID clsid = { 0x23170F69, 0x40C1, 0x278A, { 0x10, 0x00, 0x00, 0x01, 0x10, id, 0x00, 0x00 } };
    CMyComPtr<IInArchive> handler;
    if (CreateArchiver(&clsid, &IID_IInArchive, (void **)&handler) != S_OK || !handler)
    {
      *status = W7Z_UNSUPPORTED;
      return NULL;
    }
    // Stay on the caller's thread. Only 7z knows both settings.
    if (format == W7Z_FORMAT_7Z && SetProperties(handler, { { L"mt", 1u }, { L"mtf", false } }) != S_OK)
    {
      *status = W7Z_UNSUPPORTED;
      return NULL;
    }
    CInStream *streamSpec = new CInStream;
    CMyComPtr<IInStream> stream = streamSpec;
    streamSpec->Cb = *callbacks;
    COpenCallback *openSpec = new COpenCallback;
    CMyComPtr<IArchiveOpenCallback> open = openSpec;
    openSpec->Cb = *callbacks;
    openSpec->Asked = false;

    const UInt64 searchLimit = 0;   // the archive must start where the file does
    HRESULT result = handler->Open(stream, &searchLimit, open);
    *status = StatusFromHResult(result);
    if (result == S_OK)
    {
      NCOM::CPropVariant prop;
      if (handler->GetArchiveProperty(kpidErrorFlags, &prop) == S_OK && prop.vt == VT_UI4)
        *status = StatusFromFlags(prop.ulVal, openSpec->Asked);
    }
    UInt32 count = 0;
    if (*status == W7Z_OK && handler->GetNumberOfItems(&count) != S_OK)
      *status = W7Z_DAMAGED;
    if (*status != W7Z_OK)
    {
      handler->Close();
      return NULL;
    }
    w7z_archive *archive = new w7z_archive;
    archive->Handler = handler;
    archive->Cb = *callbacks;
    archive->Count = count;
    return archive;
  }
  catch (const std::bad_alloc &) { *status = W7Z_NO_MEMORY; }
  catch (...) { *status = W7Z_DAMAGED; }
  return NULL;
}

extern "C" uint32_t w7z_count(const w7z_archive *archive) { return archive->Count; }

extern "C" int w7z_describe(w7z_archive *archive, uint32_t index, const w7z_entry **entry)
{
  *entry = NULL;
  if (index >= archive->Count)
    return -1;
  try
  {
    CEntry &item = archive->Described;
    switch (item.Read(archive->Handler, index))
    {
      case CEntry::kIgnore: return 0;
      case CEntry::kBad: return -1;
      case CEntry::kOk: break;
    }
    if (item.LinkIsData)
      item.Entry.symlink = "";
    *entry = &item.Entry;
    return 1;
  }
  catch (...) { return -1; }
}

// With no indices, extracts everything.
static int Extract(w7z_archive *archive, const UInt32 *indices, UInt32 count, UInt32 first, w7z_failure *failure)
{
  CMyComPtr<IArchiveExtractCallback> holder;
  CExtractCallback *spec = NULL;
  try
  {
    spec = new CExtractCallback;
    holder = spec;
    spec->Cb = archive->Cb;
    spec->Archive = archive->Handler;
    spec->First = first;
    spec->Current = first;

    const HRESULT result = archive->Handler->Extract(indices, indices ? count : (UInt32)(Int32)-1, 0, holder);

    if (spec->Result == NArchive::NExtract::NOperationResult::kOK)
    {
      *failure = spec->Describe();
      const int status = StatusFromHResult(result);
      return status == W7Z_NOT_ARCHIVE ? W7Z_DAMAGED : status;
    }
    *failure = spec->Failure;
    switch (spec->Result)
    {
      case NArchive::NExtract::NOperationResult::kWrongPassword: return W7Z_WRONG_PASSWORD;
      case NArchive::NExtract::NOperationResult::kUnsupportedMethod: return W7Z_UNSUPPORTED;
      default: return W7Z_DAMAGED;
    }
  }
  catch (const std::bad_alloc &)
  {
    if (spec) *failure = spec->Describe();
    return W7Z_NO_MEMORY;
  }
  catch (...)
  {
    if (spec) *failure = spec->Describe();
    return W7Z_DAMAGED;
  }
}

extern "C" int w7z_extract(w7z_archive *archive, uint32_t first, w7z_failure *failure)
{
  memset(failure, 0, sizeof(*failure));
  failure->index = first;
  if (first >= archive->Count)
    return W7Z_OK;
  if (first == 0)
    return Extract(archive, NULL, 0, 0, failure);
  try
  {
    std::vector<UInt32> indices(archive->Count - first);
    for (size_t i = 0; i < indices.size(); i++)
      indices[i] = first + (UInt32)i;
    return Extract(archive, indices.data(), (UInt32)indices.size(), first, failure);
  }
  catch (...) { return W7Z_NO_MEMORY; }
}

extern "C" int w7z_extract_some(w7z_archive *archive, const uint32_t *indices, uint32_t count, w7z_failure *failure)
{
  memset(failure, 0, sizeof(*failure));
  if (count == 0)
    return W7Z_OK;
  failure->index = indices[0];
  // 7-Zip trusts these completely.
  for (uint32_t i = 0; i < count; i++)
    if (indices[i] >= archive->Count || (i > 0 && indices[i] <= indices[i - 1]))
      return W7Z_DAMAGED;
  return Extract(archive, indices, count, indices[0], failure);
}

extern "C" void w7z_close(w7z_archive *archive)
{
  if (!archive)
    return;
  try { archive->Handler->Close(); } catch (...) {}
  delete archive;
}

extern "C" const char *w7z_version(void) { return MY_VERSION; }


// ---------- Writing ----------

Z7_CLASS_IMP_COM_1(CItemStream, ISequentialInStream)
public:
  const w7z_writer *Writer;
  int64_t Handle;
  ~CItemStream() { Writer->close_item(Writer->context, Handle); }
};

Z7_COM7F_IMF(CItemStream::Read(void *data, UInt32 size, UInt32 *processed))
{
  if (processed)
    *processed = 0;
  if (size == 0)
    return S_OK;
  const int64_t count = Writer->read_item(Writer->context, Handle, data, size);
  if (count < 0)
    return kStop;
  if (processed)
    *processed = (UInt32)count;
  return S_OK;
}

Z7_CLASS_IMP_COM_1(CTextStream, ISequentialInStream)
public:
  std::string Text;
  size_t Position;
};

Z7_COM7F_IMF(CTextStream::Read(void *data, UInt32 size, UInt32 *processed))
{
  const size_t count = MyMin((size_t)size, Text.size() - Position);
  memcpy(data, Text.data() + Position, count);
  Position += count;
  if (processed)
    *processed = (UInt32)count;
  return S_OK;
}

Z7_CLASS_IMP_COM_1(CArchiveOutStream, IOutStream)
  Z7_IFACE_COM7_IMP(ISequentialOutStream)
public:
  const w7z_writer *Writer;
};

Z7_COM7F_IMF(CArchiveOutStream::Write(const void *data, UInt32 size, UInt32 *processed))
{
  const int64_t count = Writer->write(Writer->context, data, size);
  if (processed)
    *processed = count < 0 ? 0 : (UInt32)count;
  return count < 0 ? kStop : S_OK;
}

Z7_COM7F_IMF(CArchiveOutStream::Seek(Int64 offset, UInt32 origin, UInt64 *position))
{
  const int64_t result = Writer->seek(Writer->context, offset, (int)origin);
  if (result < 0)
    return kStop;
  if (position)
    *position = (UInt64)result;
  return S_OK;
}

Z7_COM7F_IMF(CArchiveOutStream::SetSize(UInt64 size))
{
  return Writer->set_size(Writer->context, (int64_t)size) == 0 ? S_OK : kStop;
}

Z7_CLASS_IMP_COM_2(CUpdateCallback, IArchiveUpdateCallback, ICryptoGetTextPassword2)
  Z7_IFACE_COM7_IMP(IProgress)
public:
  const w7z_writer *Writer;
  const char *Password;
};

Z7_COM7F_IMF(CUpdateCallback::SetTotal(UInt64)) { return S_OK; }
Z7_COM7F_IMF(CUpdateCallback::SetCompleted(const UInt64 *))
{
  return Writer->should_stop(Writer->context) ? kStop : S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetUpdateItemInfo(UInt32, Int32 *newData, Int32 *newProps, UInt32 *indexInArchive))
{
  if (newData) *newData = 1;
  if (newProps) *newProps = 1;
  if (indexInArchive) *indexInArchive = (UInt32)(Int32)-1;
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::GetProperty(UInt32 index, PROPID id, PROPVARIANT *value))
{
  NCOM::CPropVariant prop;
  w7z_item item;
  memset(&item, 0, sizeof(item));
  if (Writer->describe(Writer->context, index, &item) != 0)
    return kStop;
  switch (id)
  {
    case kpidPath:
    {
      UString path;
      ConvertUTF8ToUnicode(AString(item.path), path);
      prop = path;
      break;
    }
    case kpidIsDir: prop = item.is_directory != 0; break;
    case kpidIsAnti: prop = false; break;
    case kpidSize: prop = (UInt64)(item.symlink ? strlen(item.symlink) : (size_t)item.size); break;
    case kpidMTime:
    {
      FILETIME time;
      const UInt64 ticks = NTime::UnixTime64_To_FileTime64(item.modified);
      time.dwLowDateTime = (DWORD)ticks;
      time.dwHighDateTime = (DWORD)(ticks >> 32);
      prop = time;
      break;
    }
    // Windows attributes below, the Unix mode above, and a flag that says so.
    case kpidAttrib:
      prop = (UInt32)((item.mode << 16) | 0x8000 | (item.is_directory ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_ARCHIVE));
      break;
    default: break;
  }
  return prop.Detach(value);
}

Z7_COM7F_IMF(CUpdateCallback::GetStream(UInt32 index, ISequentialInStream **stream))
{
  *stream = NULL;
  w7z_item item;
  memset(&item, 0, sizeof(item));
  if (Writer->describe(Writer->context, index, &item) != 0)
    return kStop;
  if (item.is_directory)
    return S_OK;
  CMyComPtr<ISequentialInStream> in;
  if (item.symlink)
  {
    CTextStream *spec = new CTextStream;
    in = spec;
    spec->Text = item.symlink;
    spec->Position = 0;
  }
  else
  {
    const int64_t handle = Writer->open_item(Writer->context, index);
    if (handle < 0)
      return kStop;
    CItemStream *spec = new CItemStream;
    in = spec;
    spec->Writer = Writer;
    spec->Handle = handle;
  }
  *stream = in.Detach();
  return S_OK;
}

Z7_COM7F_IMF(CUpdateCallback::SetOperationResult(Int32)) { return S_OK; }

Z7_COM7F_IMF(CUpdateCallback::CryptoGetTextPassword2(Int32 *isDefined, BSTR *password))
{
  *password = NULL;
  *isDefined = Password != NULL;
  if (!Password)
    return S_OK;
  UString_Wipe wide;
  ConvertUTF8ToUnicode(AString(Password), wide);
  return StringToBstr(wide, password);
}

extern "C" int w7z_create(const w7z_writer *writer, uint32_t count, const char *password, int hide_names, int level, int threads, uint32_t memory_mb)
{
  try
  {
    const GUID clsid = { 0x23170F69, 0x40C1, 0x278A, { 0x10, 0x00, 0x00, 0x01, 0x10, 7, 0x00, 0x00 } };
    CMyComPtr<IOutArchive> handler;
    if (CreateArchiver(&clsid, &IID_IOutArchive, (void **)&handler) != S_OK || !handler)
      return W7Z_UNSUPPORTED;
    wchar_t memory[16];
    swprintf(memory, 16, L"%um", memory_mb);
    if (SetProperties(handler, { { L"x", (UInt32)level }, { L"d", level >= 7 ? L"64m" : level >= 5 ? L"16m" : L"1m" }, { L"mt", (UInt32)threads }, { L"memuse", memory },
        { L"he", password != NULL && hide_names != 0 } }) != S_OK)
      return W7Z_UNSUPPORTED;
    CArchiveOutStream *outSpec = new CArchiveOutStream;
    CMyComPtr<IOutStream> out = outSpec;
    outSpec->Writer = writer;
    CUpdateCallback *callbackSpec = new CUpdateCallback;
    CMyComPtr<IArchiveUpdateCallback> callback = callbackSpec;
    callbackSpec->Writer = writer;
    callbackSpec->Password = password;
    const int status = StatusFromHResult(handler->UpdateItems(out, count, callback));
    return status == W7Z_NOT_ARCHIVE ? W7Z_DAMAGED : status;
  }
  catch (const std::bad_alloc &) { return W7Z_NO_MEMORY; }
  catch (...) { return W7Z_DAMAGED; }
}
