"""Input-only blocking with Azure Language's prebuilt PII detector, never local regex."""

import json
import math
import re

import anyio
import httpx2
from azure.identity.aio import get_bearer_token_provider

from .errors import BackendError
from .settings import Settings

# Password and generic ID/account categories require the preview API. Keep this
# version fixed; never fall back to an API/policy with fewer protections.
PII_API_VERSION = "2026-05-15-preview"
PII_TIMEOUT_SECONDS = 15.0
MAX_PII_RESPONSE_BYTES = 1024 * 1024

# Explicit prebuilt types, not All/Default: names, contact details, ordinary dates,
# organization names and corporate-only tax types are outside this policy. Mixed
# personal/corporate types and public bank identifiers still block when detected.
PERSONAL_IDENTIFIER_CATEGORIES = (
    "GovernmentIssuedId",
    "NationalId",
    "PassportNumber",
    "DriversLicenseNumber",
    "ARNationalIdentityNumber",
    "AUDriversLicenseNumber",
    "AUMedicalAccountNumber",
    "AUPassportNumber",
    "AUTaxFileNumber",
    "ATIdentityCard",
    "ATTaxIdentificationNumber",
    "BENationalNumber",
    "BENationalNumberV2",
    "BRCPFNumber",
    "BRNationalIDRG",
    "BGUniformCivilNumber",
    "CADriversLicenseNumber",
    "CAHealthServiceNumber",
    "CAPassportNumber",
    "CAPersonalHealthIdentification",
    "CASocialInsuranceNumber",
    "CASocialIdentificationNumber",
    "CLIdentityCardNumber",
    "CNResidentIdentityCardNumber",
    "HRIdentityCardNumber",
    "HRNationalIDNumber",
    "HRPersonalIdentificationNumber",
    "HRPersonalIdentificationOIBNumberV2",
    "CYIdentityCard",
    "CYTaxIdentificationNumber",
    "CZPersonalIdentityNumber",
    "CZPersonalIdentityV2",
    "DKPersonalIdentificationNumber",
    "DKPersonalIdentificationV2",
    "EEPersonalIdentificationCode",
    "EUDriversLicenseNumber",
    "EUNationalIdentificationNumber",
    "EUPassportNumber",
    "EUSocialSecurityNumber",
    "EUTaxIdentificationNumber",
    "FIEuropeanHealthNumber",
    "FINationalID",
    "FINationalIDV2",
    "FIPassportNumber",
    "FRDriversLicenseNumber",
    "FRHealthInsuranceNumber",
    "FRNationalID",
    "FRPassportNumber",
    "FRSocialSecurityNumber",
    "FRTaxIdentificationNumber",
    "DEDriversLicenseNumber",
    "DEPassportNumber",
    "DEIdentityCardNumber",
    "DETaxIdentificationNumber",
    "GRNationalIDCard",
    "GRNationalIDV2",
    "GRTaxIdentificationNumber",
    "HKIdentityCardNumber",
    "HUPersonalIdentificationNumber",
    "HUTaxIdentificationNumber",
    "INPermanentAccount",
    "INUniqueIdentificationNumber",
    "IDIdentityCardNumber",
    "IEPersonalPublicServiceNumber",
    "IEPersonalPublicServiceNumberV2",
    "ILNationalID",
    "ITDriversLicenseNumber",
    "ITFiscalCode",
    "JPDriversLicenseNumber",
    "JPPassportNumber",
    "JPResidentRegistrationNumber",
    "JPSocialInsuranceNumber",
    "JPMyNumberPersonal",
    "JPResidenceCardNumber",
    "LVPersonalCode",
    "LTPersonalCode",
    "LUNationalIdentificationNumberNatural",
    "MYIdentityCardNumber",
    "MTIdentityCardNumber",
    "MTTaxIDNumber",
    "NLCitizensServiceNumber",
    "NLCitizensServiceNumberV2",
    "NLTaxIdentificationNumber",
    "NZDriversLicenseNumber",
    "NZInlandRevenueNumber",
    "NZMinistryOfHealthNumber",
    "NZSocialWelfareNumber",
    "NOIdentityNumber",
    "PHUnifiedMultiPurposeIDNumber",
    "PLIdentityCard",
    "PLNationalID",
    "PLNationalIDV2",
    "PLPassportNumber",
    "PLTaxIdentificationNumber",
    "PTCitizenCardNumber",
    "PTCitizenCardNumberV2",
    "PTTaxIdentificationNumber",
    "ROPersonalNumericalCode",
    "RUPassportNumberDomestic",
    "RUPassportNumberInternational",
    "SANationalID",
    "SGNationalRegistrationIdentityCardNumber",
    "SKPersonalNumber",
    "SITaxIdentificationNumber",
    "SIUniqueMasterCitizenNumber",
    "ZAIdentificationNumber",
    "KRResidentRegistrationNumber",
    "KRPassportNumber",
    "KRDriversLicenseNumber",
    "KRSocialSecurityNumber",
    "ESDNI",
    "ESSocialSecurityNumber",
    "ESTaxIdentificationNumber",
    "SENationalID",
    "SENationalIDV2",
    "SEPassportNumber",
    "SETaxIdentificationNumber",
    "CHSocialSecurityNumber",
    "TWNationalID",
    "TWPassportNumber",
    "TWResidentCertificate",
    "THPopulationIdentificationCode",
    "TRNationalIdentificationNumber",
    "UKDriversLicenseNumber",
    "UKElectoralRollNumber",
    "UKNationalHealthNumber",
    "UKNationalInsuranceNumber",
    "UKUniqueTaxpayerNumber",
    "USUKPassportNumber",
    "USDriversLicenseNumber",
    "USIndividualTaxpayerIdentification",
    "USSocialSecurityNumber",
    "USMedicareBeneficiaryId",
    "UAPassportNumberDomestic",
    "UAPassportNumberInternational",
)
FINANCIAL_IDENTIFIER_CATEGORIES = (
    "CreditCardNumber",
    "EUDebitCardNumber",
    "CVV",
    "BankAccountNumber",
    "ABARoutingNumber",
    "InternationalBankingAccountNumber",
    "SWIFTCode",
    "SortCode",
    "AUBankAccountNumber",
    "CABankAccountNumber",
    "ILBankAccountNumber",
    "JPBankAccountNumber",
    "NZBankAccountNumber",
    "USBankAccountNumber",
)
CREDENTIAL_CATEGORIES = (
    "Password",
    "PIN",
    "AzureDocumentDBAuthKey",
    "AzureIAASDatabaseConnectionAndSQLString",
    "AzureIoTConnectionString",
    "AzurePublishSettingPassword",
    "AzureRedisCacheString",
    "AzureSAS",
    "AzureServiceBusString",
    "AzureStorageAccountKey",
    "AzureStorageAccountGeneric",
    "SQLServerConnectionString",
)
BLOCKED_PII_CATEGORIES = (
    PERSONAL_IDENTIFIER_CATEGORIES + FINANCIAL_IDENTIFIER_CATEGORIES + CREDENTIAL_CATEGORIES
)


def guardrail_unavailable() -> BackendError:
    return BackendError(
        503,
        "input_guardrail_unavailable",
        "The input safety check is unavailable. Please try again later.",
    )


def _unique_fields(pairs: list[tuple[str, object]]) -> dict:
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Invalid safety result.")
        result[key] = value
    return result


def _reject_constant(value: str) -> None:
    raise ValueError("Invalid safety result.")


def _analysis_document(payload: object, kind: str) -> dict:
    """Require a complete successful document; HTTP 200 can contain document errors."""
    if not isinstance(payload, dict) or payload.get("kind") != kind:
        raise ValueError("Invalid safety result.")
    results = payload.get("results")
    if (
        not isinstance(results, dict)
        or results.get("errors") != []
        or not isinstance(results.get("modelVersion"), str)
        or not results["modelVersion"].strip()
    ):
        raise ValueError("Invalid safety result.")
    documents = results.get("documents")
    if not isinstance(documents, list) or len(documents) != 1:
        raise ValueError("Invalid safety result.")
    document = documents[0]
    if (
        not isinstance(document, dict)
        or document.get("id") != "input"
        or document.get("warnings") != []
    ):
        # Includes DocumentTruncated/unsupported analysis warnings: never scan a prefix only.
        raise ValueError("Incomplete safety result.")
    return document


def _input_language(payload: object) -> str:
    document = _analysis_document(payload, "LanguageDetectionResults")
    language = document.get("detectedLanguage")
    if (
        not isinstance(language, dict)
        or not isinstance(language.get("iso6391Name"), str)
        or not re.fullmatch(r"[a-z]{2,3}(?:-[A-Za-z]{2,4})?", language["iso6391Name"])
        or language["iso6391Name"] in {"und", "mul"}
        or type(language.get("confidenceScore")) not in (int, float)
        or not math.isfinite(language["confidenceScore"])
        or not 0 <= language["confidenceScore"] <= 1
    ):
        raise ValueError("Input language could not be determined.")
    return language["iso6391Name"]


def _has_detection(payload: object, question: str) -> bool:
    document = _analysis_document(payload, "PiiEntityRecognitionResults")
    # With an explicit language, Azure does not return detectedLanguage on PII
    # documents. Successful analysis is proved by the document result, not optional metadata.
    if not isinstance(document.get("redactedText"), str):
        raise ValueError("Incomplete safety result.")
    entities = document.get("entities")
    if not isinstance(entities, list) or len(entities) > 4000:
        raise ValueError("Invalid safety result.")
    for entity in entities:
        if not isinstance(entity, dict):
            raise ValueError("Invalid safety result.")
        category = entity.get("type") or entity.get("category")
        confidence = entity.get("confidenceScore")
        if (
            not isinstance(category, str)
            or category not in BLOCKED_PII_CATEGORIES
            or type(confidence) not in (int, float)
            or not math.isfinite(confidence)
            or not 0 <= confidence <= 1
        ):
            raise ValueError("Invalid safety result.")
    if not entities and document["redactedText"] != question:
        # Without detections the default character-mask result must be the complete
        # original question, not a silently truncated/mismatched analysis.
        raise ValueError("Incomplete safety result.")
    # Every returned detection blocks, even at low confidence. Never persist entity text.
    return bool(entities)


class AsyncPiiClient:
    def __init__(self, settings: Settings, credential) -> None:
        settings.require_input_guardrail()
        self._endpoint = settings.language_endpoint.removesuffix("/")
        self._token = get_bearer_token_provider(
            credential, "https://cognitiveservices.azure.com/.default"
        )
        self._session = httpx2.AsyncClient(trust_env=False, follow_redirects=False)

    async def _analyze(self, payload: dict, token: str, *, timeout: float) -> object:
        if not math.isfinite(timeout) or timeout <= 0:
            raise TimeoutError("The input safety deadline expired.")
        async with self._session.stream(
            "POST",
            f"{self._endpoint}/language/:analyze-text",
            params={"api-version": PII_API_VERSION},
            headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
            json=payload,
            timeout=httpx2.Timeout(min(PII_TIMEOUT_SECONDS, timeout), connect=min(5.0, timeout)),
        ) as response:
            # Never read an error/redirect body that could echo input or tokens.
            if response.status_code != 200:
                raise ValueError("Safety service unavailable.")
            body = bytearray()
            async for chunk in response.aiter_bytes(chunk_size=8192):
                if len(body) + len(chunk) > MAX_PII_RESPONSE_BYTES:
                    raise ValueError("Safety response is too large.")
                body.extend(chunk)
            return json.loads(
                body, object_pairs_hook=_unique_fields, parse_constant=_reject_constant
            )

    async def check(self, question: str, *, timeout: float) -> None:
        if not isinstance(question, str) or not question.strip() or len(question) > 4000:
            raise BackendError(422, "invalid_request", "The request body is invalid.")
        detected = False
        try:
            # Token acquisition and BOTH analyses share one bounded budget. The
            # deployed PII endpoint rejects "auto" even though the docs list it.
            # Use the prebuilt LanguageDetection operation, not a local heuristic
            # or an English fallback that could miss Japanese identifiers.
            guardrail_timeout = min(PII_TIMEOUT_SECONDS, timeout)
            with anyio.fail_after(guardrail_timeout) as budget:
                token = await self._token()
                language_result = await self._analyze(
                    {
                        "kind": "LanguageDetection",
                        "parameters": {"modelVersion": "latest", "loggingOptOut": True},
                        "analysisInput": {"documents": [{"id": "input", "text": question}]},
                    },
                    token,
                    # Floating-point deadline subtraction can round up slightly;
                    # keep every transport timeout within the caller's cap too.
                    timeout=min(guardrail_timeout, budget.deadline - anyio.current_time()),
                )
                language = _input_language(language_result)
                pii_result = await self._analyze(
                    {
                        "kind": "PiiEntityRecognition",
                        "parameters": {
                            "modelVersion": "latest",
                            "loggingOptOut": True,
                            "piiCategories": list(BLOCKED_PII_CATEGORIES),
                            "confidenceScoreThreshold": {"default": 0.0},
                            "stringIndexType": "UnicodeCodePoint",
                        },
                        "analysisInput": {
                            "documents": [{"id": "input", "language": language, "text": question}]
                        },
                    },
                    token,
                    timeout=min(guardrail_timeout, budget.deadline - anyio.current_time()),
                )
                detected = _has_detection(pii_result, question)
                await anyio.lowlevel.checkpoint()
        except Exception:
            # No SDK/HTTP body, question, detected value or service diagnostic escapes.
            # Cancellation is BaseException and propagates instead of becoming a pass.
            raise guardrail_unavailable() from None
        if detected:
            raise BackendError(
                400,
                "input_pii_detected",
                "Your question contains sensitive personal or credential information. "
                "Please remove it and try again.",
            )

    async def close(self) -> None:
        await self._session.aclose()
