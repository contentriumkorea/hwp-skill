# 공개 구역 표시 데이터 시험 자료

- `section-presentation-a.bin`은 공개 [복학원서.hwp](https://github.com/edwardkim/rhwp/blob/c200afa55c4a8f27ba8ea7530d95bb05f072fd68/samples/%EB%B3%B5%ED%95%99%EC%9B%90%EC%84%9C.hwp)의 구역 정의 직속 CTRL_DATA 280바이트다. 원본 Git blob `6d1f3c6adc5b939e816c9472d127d43eaa7b32ab`, 발췌 SHA-256 `7b7d797f78e5a30707da88a1cfa369ffcbbbb0f63dc04c2524a84e674732f12c`.
- `section-presentation-b.bin`은 공개 [hwp3-sample16-hwp5.hwp](https://github.com/edwardkim/rhwp/blob/c200afa55c4a8f27ba8ea7530d95bb05f072fd68/samples/hwp3-sample16-hwp5.hwp)의 동일 위치 280바이트다. 원본 Git blob `f952b7633732d6e510b49f8805116d0a65b93bb0`, 발췌 SHA-256 `6e323a37209ca780bdb2478ab7095b7187f0f790b2445e97b003739f65d9856c`.
- 두 데이터는 중첩된 항목의 순서만 다르다. 해당 저장소의 같은 이름 HWPX에서 같은 프레젠테이션과 선형 그라데이션을 확인했다. HWPX 파일 Git blob은 각각 `7553878534bc6931bbdcc6ae6074928565d62ddc`, `119f835b1a7d296e21a43e91715c52ebf1ecb912`다.
- 첫 번째 HWP/HWPX는 독립 텍스트 판독 시 일부 문단이 일치하지 않는다. 쌍이 동일 편집 시점의 직접 변환본이라는 증거는 없고, 한컴 조판과 표시 동작도 이 시험으로 입증하지 않는다. 시험 자료에는 공개 문서의 구조 데이터만 포함하며 본문은 포함하지 않는다.
